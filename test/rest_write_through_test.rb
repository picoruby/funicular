# Tests for the REST wiring of decisions 5/6: responses decode through
# the shared codec, and successful REST calls mirror rows into the
# replica through the single apply entry point BEFORE user callbacks
# run. HTTP is stubbed at the module level (each Picotest file runs in
# its own VM); the replica handle is injected by overriding
# Model.replica_db, the same seam DB.boot will use.

module Funicular
  module HTTP
    class << self
      # A queued response wins over the fixed $wt_response, so one test
      # can script a 304 followed by a 200. With $wt_hold, the block
      # waits in $wt_held: the test gives it a response later, after a
      # write.
      def get(url, headers: nil, &block)
        $wt_calls << ["GET", url]
        $wt_headers << headers
        if $wt_hold
          $wt_held << block
          return
        end
        response = $wt_queue.empty? ? $wt_response : $wt_queue.shift
        block.call(response) if block
      end

      def post(url, body = nil, &block)
        $wt_calls << ["POST", url]
        block.call($wt_response) if block
      end

      def patch(url, body = nil, &block)
        $wt_calls << ["PATCH", url]
        block.call($wt_response) if block
      end

      def delete(url, &block)
        $wt_calls << ["DELETE", url]
        block.call($wt_response) if block
      end
    end
  end
end

class RestWriteThroughTest < Picotest::Test
  SCHEMA = {
    "attributes" => {
      "id" => { "readonly" => true, "type" => "integer" },
      "title" => { "type" => "string" },
      "done" => { "type" => "boolean" },
      "created_at" => { "type" => "datetime" },
    },
    "endpoints" => {
      "all" => { "path" => "/wt_posts" },
      "find" => { "path" => "/wt_posts/:id" },
      "create" => { "path" => "/wt_posts" },
      "update" => { "path" => "/wt_posts/:id" },
      "destroy" => { "path" => "/wt_posts/:id" },
    },
  }

  def setup
    $wt_db = SQLite3::Database.new(":memory:")
    $wt_calls = []
    $wt_headers = []
    $wt_queue = []
    $wt_hold = false
    $wt_held = []
    $wt_response = nil
    $wt_notified = 0
    define_models
    Funicular::DB.build_replica_tables($wt_db, [WtPost, WtDigest])
  end

  def teardown
    $wt_db.close
  end

  def define_models
    return if Object.const_defined?(:WtPost)

    Object.const_set(:WtPost, Class.new(Funicular::Model))
    WtPost.class_eval do
      table_name "wt_posts"

      def self.replica_db
        $wt_db
      end

      # Local reads (the 304 path answers from the replica) go through
      # the same in-memory handle.
      def self.local_db
        $wt_db
      end

      def self.local_table_changed
        $wt_notified += 1
      end
    end
    WtPost.load_schema(SCHEMA)

    # A second replica model on the same database and the same paths.
    Object.const_set(:WtDigest, Class.new(Funicular::Model))
    WtDigest.class_eval do
      table_name "wt_digests"

      def self.replica_db
        $wt_db
      end

      def self.local_db
        $wt_db
      end
    end
    WtDigest.load_schema(SCHEMA)

    Object.const_set(:WtSession, Class.new(Funicular::Model))
    WtSession.class_eval do
      storage :ephemeral
    end
    WtSession.load_schema(SCHEMA)

    # No replica_db override: the default nil keeps write-through inert.
    Object.const_set(:WtBare, Class.new(Funicular::Model))
    WtBare.class_eval do
      table_name "wt_bare_posts"
    end
    WtBare.load_schema(SCHEMA)
  end

  def ok(data)
    Funicular::HTTP::Response.new(200, data)
  end

  # ---- codec on REST init ----

  def test_initialize_decodes_rest_types
    post = WtPost.new({ "done" => 1, "created_at" => "2024-01-01T00:00:00Z" })
    assert_equal(true, post.done)
    assert_equal(true, post.created_at.is_a?(Time))
    passthrough = WtPost.new({ "done" => false, "title" => "t" })
    assert_equal(false, passthrough.done)
    assert_equal("t", passthrough.title)
  end

  # ---- write-through ----

  def test_all_upserts_rows_before_the_callback_and_decodes
    $wt_response = ok([
      { "id" => 1, "title" => "a", "done" => true,
        "created_at" => "2024-01-02T09:00:00+09:00" },
      { "id" => 2, "title" => "b", "done" => false,
        "created_at" => "2024-01-03T00:00:00Z" },
    ])
    rows_inside = nil
    got = nil
    WtPost.all do |instances, error|
      rows_inside = $wt_db.execute("SELECT COUNT(*) FROM wt_posts")[0][0]
      got = instances
    end
    assert_equal(2, rows_inside)
    assert_equal(true, got[0].done)
    assert_equal(true, got[0].created_at.is_a?(Time))
    row = $wt_db.execute(
      "SELECT done, created_at FROM wt_posts WHERE id = 1")[0]
    assert_equal([1, "2024-01-02T00:00:00Z"], row)
  end

  def test_all_applies_the_whole_collection_or_nothing
    $wt_response = ok([
      { "id" => 1, "title" => "good" },
      { "id" => 2, "title" => "bad", "created_at" => "not-a-date" },
    ])
    called = false
    raised = false
    begin
      WtPost.all { |instances, e| called = true }
    rescue ArgumentError
      raised = true
    end
    assert_equal(true, raised)
    assert_equal(false, called)
    # The first row rolled back with the second: no partial apply.
    assert_equal(0, $wt_db.execute("SELECT COUNT(*) FROM wt_posts")[0][0])
    assert_equal(0, $wt_notified)
  end

  def test_all_fires_one_change_event_per_batch
    $wt_response = ok([
      { "id" => 1, "title" => "a" },
      { "id" => 2, "title" => "b" },
      { "id" => 3, "title" => "c" },
    ])
    WtPost.all { |instances, e| }
    assert_equal(1, $wt_notified)
  end

  def test_find_upserts_before_the_callback
    $wt_response = ok({ "id" => 7, "title" => "found", "done" => false })
    inside = nil
    WtPost.find(7) do |post, error|
      inside = $wt_db.execute("SELECT title FROM wt_posts WHERE id = 7")[0]
    end
    assert_equal(["found"], inside)
  end

  def test_create_upserts_the_server_row
    $wt_response = ok({ "id" => 3, "title" => "server-normalized",
                        "done" => false })
    WtPost.create(title: "raw")
    assert_equal("server-normalized",
      $wt_db.execute("SELECT title FROM wt_posts WHERE id = 3")[0][0])
  end

  def test_update_upserts_and_applies_decoded_values
    post = WtPost.new({ "id" => 9, "title" => "old" })
    post.title = "sent"
    $wt_response = ok({ "id" => 9, "title" => "SERVER", "done" => true,
                        "created_at" => "2024-02-01T00:00:00Z" })
    inside = nil
    post.update do |updated, error|
      inside = $wt_db.execute("SELECT title FROM wt_posts WHERE id = 9")[0][0]
    end
    assert_equal("SERVER", inside)
    assert_equal("SERVER", post.title)
    assert_equal(true, post.done)
    assert_equal(true, post.created_at.is_a?(Time))
  end

  def test_destroy_deletes_the_replica_row
    Funicular::DB.replica_upsert($wt_db, WtPost, { "id" => 4, "title" => "x" })
    $wt_response = ok(nil)
    inside = nil
    WtPost.destroy(4) do |ok_flag, error|
      inside = $wt_db.execute("SELECT COUNT(*) FROM wt_posts")[0][0]
    end
    assert_equal(0, inside)
  end

  def test_rest_error_writes_nothing
    $wt_response = Funicular::HTTP::Response.new(422, { "errors" => ["nope"] })
    WtPost.create(title: "x") { |r, e| }
    assert_equal(0, $wt_db.execute("SELECT COUNT(*) FROM wt_posts")[0][0])
  end

  def test_disabled_local_database_keeps_rest_working_without_write_through
    assert_equal(false, Funicular::DB.local_database_enabled?)
    $wt_response = ok({ "id" => 1, "title" => "a" })
    got = nil
    WtBare.find(1) { |post, e| got = post }
    assert_equal("a", got.title)
    assert_equal(0, $wt_notified)
  end

  def test_ephemeral_models_do_not_write_through
    $wt_response = ok({ "id" => 1, "title" => "a" })
    WtSession.find(1) { |s, e| }
    assert_equal(0, $wt_db.execute("SELECT COUNT(*) FROM wt_posts")[0][0])
  end

  # ---- server-side validation errors (422 with { errors: record.errors }) ----

  def test_create_maps_a_422_errors_hash_onto_errors
    $wt_response = Funicular::HTTP::Response.new(422,
      { "errors" => { "title" => ["can't be blank", "is too short"],
                      "base" => "nope" } })
    got = nil
    WtPost.create(title: "x") { |r, e| got = e }
    assert_equal(true, got.is_a?(Funicular::Model::Errors))
    assert_equal(["can't be blank", "is too short"], got[:title])
    assert_equal(["nope"], got[:base])
    assert_equal("Title can't be blank, Title is too short, Base nope", got.to_s)
  end

  def test_update_replaces_the_records_errors_from_a_422
    post = WtPost.new({ "id" => 9, "title" => "old" })
    post.title = ""
    $wt_response = Funicular::HTTP::Response.new(422,
      { "errors" => { "title" => ["can't be blank"] } })
    got = nil
    post.update { |r, e| got = e }
    assert_equal(["can't be blank"], post.errors[:title])
    assert_equal(true, got.equal?(post.errors))
  end

  def test_other_error_shapes_stay_strings
    $wt_response = Funicular::HTTP::Response.new(422, { "errors" => ["a", "b"] })
    got = nil
    WtPost.create(title: "x") { |r, e| got = e }
    assert_equal("a, b", got)
    $wt_response = Funicular::HTTP::Response.new(500, { "error" => "boom" })
    WtPost.create(title: "x") { |r, e| got = e }
    assert_equal("boom", got)
  end

  # ---- conditional GET: the replica as an HTTP cache ----

  def tagged(data, etag, cache_control = nil)
    Funicular::HTTP::Response.new(200, data, etag, cache_control)
  end

  def not_modified
    Funicular::HTTP::Response.new(304, nil, "\"v1\"")
  end

  def test_all_remembers_the_etag_and_revalidates
    $wt_response = tagged([{ "id" => 2, "title" => "b" }, { "id" => 1, "title" => "a" }], "\"v1\"")
    WtPost.all { |r, e| }
    assert_equal([nil], $wt_headers)
    stored = Funicular::DB.read_meta($wt_db, "http:wt_posts:/wt_posts")
    assert_equal({ "etag" => "\"v1\"", "ids" => [2, 1] }, JSON.parse(stored))

    $wt_response = not_modified
    got = nil
    err = nil
    WtPost.all { |r, e| got = r; err = e }
    assert_equal({ "If-None-Match" => "\"v1\"" }, $wt_headers[1])
    assert_nil(err)
    assert_equal([2, 1], got.map { |p| p.id })
    assert_equal("b", got[0].title)
    # No upsert on a 304: one change event from the first fetch only.
    assert_equal(1, $wt_notified)
  end

  def test_find_revalidates_a_single_record
    $wt_response = tagged({ "id" => 7, "title" => "found" }, "W/\"abc\"")
    WtPost.find(7) { |r, e| }
    $wt_response = not_modified
    got = nil
    WtPost.find(7) { |r, e| got = r }
    assert_equal({ "If-None-Match" => "W/\"abc\"" }, $wt_headers[1])
    assert_equal("found", got.title)
  end

  def test_a_304_with_rows_missing_from_the_replica_refetches_once
    $wt_response = tagged([{ "id" => 1, "title" => "a" }], "\"v1\"")
    WtPost.all { |r, e| }
    $wt_db.execute("DELETE FROM wt_posts")
    $wt_queue = [not_modified, tagged([{ "id" => 1, "title" => "again" }], "\"v2\"")]
    got = nil
    WtPost.all { |r, e| got = r }
    assert_equal(3, $wt_calls.size)
    assert_nil($wt_headers[2])
    assert_equal("again", got[0].title)
    assert_equal("\"v2\"", JSON.parse(Funicular::DB.read_meta($wt_db, "http:wt_posts:/wt_posts"))["etag"])
  end

  def test_no_store_and_missing_etags_are_not_remembered
    $wt_response = tagged([{ "id" => 1, "title" => "a" }], "\"v1\"", "no-store")
    WtPost.all { |r, e| }
    assert_nil(Funicular::DB.read_meta($wt_db, "http:wt_posts:/wt_posts"))
    $wt_response = tagged([{ "id" => 1, "title" => "a" }], "\"v1\"")
    WtPost.all { |r, e| }
    assert_equal(false, Funicular::DB.read_meta($wt_db, "http:wt_posts:/wt_posts").nil?)
    $wt_response = ok([{ "id" => 1, "title" => "a" }])
    WtPost.all { |r, e| }
    assert_nil(Funicular::DB.read_meta($wt_db, "http:wt_posts:/wt_posts"))
  end

  # The cache entry lists ids in one model's table; another model that
  # GETs the same path must not revalidate against it.
  def test_two_models_on_one_path_keep_separate_cache_entries
    $wt_response = tagged([{ "id" => 1, "title" => "a" }], "\"v1\"")
    WtPost.all { |r, e| }
    WtDigest.all { |r, e| }
    assert_equal([nil, nil], $wt_headers)
    $wt_response = not_modified
    got = nil
    WtDigest.all { |r, e| got = r }
    assert_equal({ "If-None-Match" => "\"v1\"" }, $wt_headers[2])
    assert_equal(["WtDigest"], got.map { |d| d.class.to_s })
  end

  def test_partial_representations_merge_into_one_replica_row
    $wt_response = ok([{ "id" => 1, "title" => "summary" }])
    WtPost.all { |r, e| }
    $wt_response = ok({ "id" => 1, "done" => true })
    WtPost.find(1) { |r, e| }
    assert_equal(["summary", 1],
      $wt_db.execute("SELECT title, done FROM wt_posts WHERE id = 1")[0])
    # An explicit null IS written.
    $wt_response = ok({ "id" => 1, "title" => nil })
    WtPost.find(1) { |r, e| }
    assert_equal([nil, 1],
      $wt_db.execute("SELECT title, done FROM wt_posts WHERE id = 1")[0])
    # An id-only row is a no-op on an existing row.
    $wt_response = ok({ "id" => 1 })
    WtPost.find(1) { |r, e| }
    assert_equal([nil, 1],
      $wt_db.execute("SELECT title, done FROM wt_posts WHERE id = 1")[0])
  end

  # ---- a 304 for a path whose rows another response wrote since ----

  # One id, two representations by the query (a singular resource read
  # with ?tab=a and ?tab=b). The row holds the last one written, so a
  # 304 for the first path cannot be answered from it.
  def test_a_304_is_not_answered_with_what_another_path_wrote
    $wt_response = tagged([{ "id" => 1, "title" => "tab a" }], "\"a1\"")
    WtPost.all(tab: "a") { |r, e| }
    $wt_response = tagged([{ "id" => 1, "title" => "tab b" }], "\"b1\"")
    WtPost.all(tab: "b") { |r, e| }

    # The server: 304 for If-None-Match "a1", the body without it.
    $wt_queue = [not_modified, tagged([{ "id" => 1, "title" => "tab a" }], "\"a1\"")]
    got = nil
    WtPost.all(tab: "a") { |r, e| got = r }
    assert_equal("tab a", got[0].title)
  end

  # The response of create has the id of a record that find read
  # before, with another representation.
  def test_find_after_create_does_not_answer_with_the_create_response
    $wt_response = tagged({ "id" => 7, "title" => "as find shows it" }, "\"f1\"")
    WtPost.find(7) { |r, e| }
    $wt_response = ok({ "id" => 7, "title" => "as create answers" })
    WtPost.create(title: "x") { |r, e| }

    $wt_queue = [not_modified, tagged({ "id" => 7, "title" => "as find shows it" }, "\"f1\"")]
    got = nil
    WtPost.find(7) { |r, e| got = r }
    assert_equal("as find shows it", got.title)
  end

  def etag_of(path)
    stored = Funicular::DB.read_meta($wt_db, "http:wt_posts:#{path}")
    stored && JSON.parse(stored)["etag"]
  end

  # The use that the merge is for: an index summary and a show detail
  # fill one row between them. No value is replaced, so both entries
  # stay and both paths are answered from the replica.
  def test_representations_that_agree_keep_their_etag_entries
    $wt_response = tagged([{ "id" => 1, "title" => "a" }], "\"index\"")
    WtPost.all { |r, e| }
    $wt_response = tagged({ "id" => 1, "title" => "a", "done" => true }, "\"show\"")
    WtPost.find(1) { |r, e| }
    assert_equal("\"index\"", etag_of("/wt_posts"))
    assert_equal("\"show\"", etag_of("/wt_posts/1"))

    $wt_response = not_modified
    got = nil
    WtPost.all { |r, e| got = r }
    assert_equal({ "If-None-Match" => "\"index\"" }, $wt_headers[2])
    assert_equal(true, got[0].done)
    # The same values again replace nothing.
    $wt_response = tagged({ "id" => 1, "title" => "a", "done" => true }, "\"show\"")
    WtPost.find(1) { |r, e| }
    assert_equal("\"index\"", etag_of("/wt_posts"))
  end

  # A write that replaces a value ends every entry of the table but the
  # entry of the response that is written.
  def test_a_replaced_value_ends_the_etag_entries_of_the_table
    $wt_response = tagged([{ "id" => 1, "title" => "a" }, { "id" => 2, "title" => "b" }], "\"index\"")
    WtPost.all { |r, e| }
    $wt_response = tagged({ "id" => 2, "title" => "b" }, "\"show2\"")
    WtPost.find(2) { |r, e| }
    $wt_response = tagged([{ "id" => 1, "title" => "digest" }], "\"digests\"")
    WtDigest.all { |r, e| }

    $wt_response = tagged({ "id" => 1, "title" => "changed" }, "\"show1\"")
    WtPost.find(1) { |r, e| }
    assert_nil(etag_of("/wt_posts"))
    assert_nil(etag_of("/wt_posts/2"))
    assert_equal("\"show1\"", etag_of("/wt_posts/1"))
    # The entries of another table stay.
    assert_equal(false, Funicular::DB.read_meta($wt_db, "http:wt_digests:/wt_posts").nil?)
  end

  def test_an_update_that_changes_a_value_ends_the_etag_entries
    $wt_response = tagged([{ "id" => 1, "title" => "a" }], "\"index\"")
    WtPost.all { |r, e| }
    post = WtPost.new({ "id" => 1, "title" => "a" })
    $wt_response = ok({ "id" => 1, "title" => "edited" })
    post.update(title: "edited") { |r, e| }
    assert_nil(etag_of("/wt_posts"))
  end

  # null is a value that the server sent: a value over it is a new fill,
  # a null over a value is a replacement.
  def test_a_null_over_a_value_ends_the_entries_and_a_value_over_null_does_not
    $wt_response = tagged([{ "id" => 1, "title" => nil }], "\"index\"")
    WtPost.all { |r, e| }
    $wt_response = ok({ "id" => 1, "title" => "filled" })
    WtPost.find(1) { |r, e| }
    assert_equal("\"index\"", etag_of("/wt_posts"))

    $wt_response = ok({ "id" => 1, "title" => nil })
    WtPost.find(1) { |r, e| }
    assert_nil(etag_of("/wt_posts"))
  end

  def test_absorb_lands_rows_like_a_fetch
    WtPost.absorb([{ "id" => 1, "title" => "ssr", "done" => 1 },
                   { "id" => 2, "title" => "seeded" }])
    assert_equal(2, $wt_db.execute("SELECT COUNT(*) FROM wt_posts")[0][0])
    assert_equal(1, $wt_notified)
    assert_equal(true, WtPost.local.find(1).done)
    # Nothing to absorb is nothing done; no replica is nothing done.
    WtPost.absorb([])
    WtPost.absorb(nil)
    WtSession.absorb([{ "id" => 3 }])
    assert_equal(1, $wt_notified)
    assert_equal(0, $wt_calls.size)
  end

  def test_ephemeral_and_unbooted_models_never_send_if_none_match
    $wt_response = tagged({ "id" => 1, "title" => "a" }, "\"v1\"")
    WtSession.find(1) { |s, e| }
    WtSession.find(1) { |s, e| }
    WtBare.find(1) { |s, e| }
    WtBare.find(1) { |s, e| }
    assert_equal([nil, nil, nil, nil], $wt_headers)
  end

  # ---- a DELETE of a row that the server does not have ----

  def test_destroy_with_404_or_410_deletes_the_replica_row
    Funicular::DB.replica_upsert($wt_db, WtPost, { "id" => 4, "title" => "x" })
    Funicular::DB.replica_upsert($wt_db, WtPost, { "id" => 5, "title" => "y" })
    $wt_response = Funicular::HTTP::Response.new(404, nil)
    got = nil
    WtPost.destroy(4) { |ok_flag, error| got = [ok_flag, error] }
    assert_equal([true, nil], got)
    $wt_response = Funicular::HTTP::Response.new(410, nil)
    WtPost.destroy(5) { |ok_flag, error| got = [ok_flag, error] }
    assert_equal([true, nil], got)
    assert_equal(0, $wt_db.execute("SELECT COUNT(*) FROM wt_posts")[0][0])
  end

  def test_destroy_with_another_error_keeps_the_replica_row
    Funicular::DB.replica_upsert($wt_db, WtPost, { "id" => 4, "title" => "x" })
    $wt_response = Funicular::HTTP::Response.new(0, { "error" => "network error" })
    got = nil
    WtPost.destroy(4) { |ok_flag, error| got = ok_flag }
    assert_nil(got)
    assert_equal(1, $wt_db.execute("SELECT COUNT(*) FROM wt_posts")[0][0])
  end

  # ---- a GET that a write overtook ----

  def test_an_index_that_a_destroy_overtook_is_sent_again
    Funicular::DB.replica_upsert($wt_db, WtPost, { "id" => 1, "title" => "a" })
    Funicular::DB.replica_upsert($wt_db, WtPost, { "id" => 2, "title" => "b" })
    $wt_hold = true
    got = nil
    WtPost.all { |posts, error| got = posts }
    $wt_hold = false
    $wt_response = ok(nil)
    WtPost.destroy(2) { |ok_flag, error| }
    # The second GET gets the index after the DELETE.
    $wt_response = tagged([{ "id" => 1, "title" => "a" }], "\"v2\"")
    $wt_held[0].call(tagged([{ "id" => 1, "title" => "a" }, { "id" => 2, "title" => "b" }], "\"v1\""))
    assert_equal(["GET", "DELETE", "GET"], $wt_calls.map { |c| c[0] })
    assert_nil($wt_headers[1])
    assert_equal([1], got.map { |p| p.id })
    assert_equal([[1]], $wt_db.execute("SELECT id FROM wt_posts"))
    assert_equal({ "etag" => "\"v2\"", "ids" => [1] },
      JSON.parse(Funicular::DB.read_meta($wt_db, "http:wt_posts:/wt_posts")))
  end

  def test_a_find_that_an_update_overtook_is_sent_again
    $wt_hold = true
    got = nil
    WtPost.find(9) { |post, error| got = post }
    $wt_hold = false
    post = WtPost.new({ "id" => 9, "title" => "old" })
    $wt_response = ok({ "id" => 9, "title" => "new" })
    post.update(title: "new") { |p, e| }
    $wt_held[0].call(ok({ "id" => 9, "title" => "old" }))
    assert_equal(2, $wt_calls.count { |c| c[0] == "GET" })
    assert_equal("new", got.title)
    assert_equal([["new"]], $wt_db.execute("SELECT title FROM wt_posts WHERE id = 9"))
  end

  def test_a_get_overtaken_twice_goes_to_the_block_only
    Funicular::DB.replica_upsert($wt_db, WtPost, { "id" => 1, "title" => "a" })
    Funicular::DB.replica_upsert($wt_db, WtPost, { "id" => 2, "title" => "b" })
    $wt_hold = true
    got = nil
    WtPost.all { |posts, error| got = posts }
    $wt_response = ok(nil)
    WtPost.destroy(2) { |ok_flag, error| }
    # The first response starts the second GET, which waits too.
    $wt_held[0].call(tagged([{ "id" => 1, "title" => "a" }, { "id" => 2, "title" => "b" }], "\"v1\""))
    WtPost.destroy(1) { |ok_flag, error| }
    $wt_held[1].call(tagged([{ "id" => 1, "title" => "a" }], "\"v2\""))
    assert_equal(2, $wt_calls.count { |c| c[0] == "GET" })
    assert_equal([1], got.map { |p| p.id })
    assert_equal(0, $wt_db.execute("SELECT COUNT(*) FROM wt_posts")[0][0])
    assert_nil(Funicular::DB.read_meta($wt_db, "http:wt_posts:/wt_posts"))
  end

  def test_a_get_with_no_write_meanwhile_is_sent_once
    $wt_hold = true
    WtPost.all { |posts, error| }
    $wt_hold = false
    $wt_held[0].call(ok([{ "id" => 1, "title" => "a" }]))
    assert_equal(1, $wt_calls.size)
    assert_equal(1, $wt_db.execute("SELECT COUNT(*) FROM wt_posts")[0][0])
  end

  # ---- a row that the server does not have ----

  def post_ids
    $wt_db.execute("SELECT id FROM wt_posts ORDER BY id").map { |row| row[0] }
  end

  def listed(path)
    stored = Funicular::DB.read_meta($wt_db, "list:wt_posts:#{path}")
    stored && JSON.parse(stored)
  end

  def test_a_fetch_remembers_the_ids_of_its_path_without_an_etag
    $wt_response = ok([{ "id" => 2, "title" => "b" }, { "id" => 1, "title" => "a" }])
    WtPost.all { |r, e| }
    assert_equal([2, 1], listed("/wt_posts"))
    $wt_response = tagged({ "id" => 7, "title" => "found" }, "\"v1\"", "no-store")
    WtPost.find(7) { |r, e| }
    assert_equal([7], listed("/wt_posts/7"))
  end

  def test_a_row_that_its_only_path_drops_leaves_the_replica
    $wt_response = ok([{ "id" => 1, "title" => "a" }, { "id" => 2, "title" => "b" }])
    WtPost.all { |r, e| }
    $wt_notified = 0
    $wt_response = ok([{ "id" => 1, "title" => "a" }])
    WtPost.all { |r, e| }
    assert_equal([1], post_ids)
    assert_equal([1], listed("/wt_posts"))
    # The upsert and the delete are one change.
    assert_equal(1, $wt_notified)
  end

  def test_an_empty_index_removes_the_rows_that_it_listed
    $wt_response = ok([{ "id" => 1, "title" => "a" }])
    WtPost.all { |r, e| }
    $wt_notified = 0
    $wt_response = ok([])
    WtPost.all { |r, e| }
    assert_equal([], post_ids)
    assert_equal(1, $wt_notified)
    # Nothing listed and nothing removed is no change.
    WtPost.all { |r, e| }
    assert_equal(1, $wt_notified)
  end

  def test_a_row_that_another_path_lists_stays
    $wt_response = ok([{ "id" => 1, "title" => "a" }, { "id" => 2, "title" => "b" }])
    WtPost.all(page: 1) { |r, e| }
    $wt_response = ok([{ "id" => 2, "title" => "b" }, { "id" => 3, "title" => "c" }])
    WtPost.all(page: 2) { |r, e| }
    # Page 1 drops both rows. Page 2 lists the row 2.
    $wt_response = ok([{ "id" => 0, "title" => "new" }])
    WtPost.all(page: 1) { |r, e| }
    assert_equal([0, 2, 3], post_ids)
  end

  # A row that no path lists: a create before the first fetch of its
  # path, and an absorb without params.
  def test_a_row_that_no_path_lists_is_not_dropped
    $wt_response = ok({ "id" => 8, "title" => "created" })
    WtPost.create(title: "created") { |r, e| }
    $wt_response = ok([{ "id" => 1, "title" => "a" }])
    WtPost.all { |r, e| }
    WtPost.absorb([{ "id" => 9, "title" => "seeded" }])
    $wt_response = ok([{ "id" => 1, "title" => "a" }])
    WtPost.all { |r, e| }
    assert_equal([1, 8, 9], post_ids)
  end

  def test_a_dropped_row_of_another_model_stays
    $wt_response = ok([{ "id" => 1, "title" => "a" }])
    WtPost.all { |r, e| }
    WtDigest.all { |r, e| }
    $wt_response = ok([])
    WtPost.all { |r, e| }
    assert_equal([], post_ids)
    assert_equal(1, $wt_db.execute("SELECT COUNT(*) FROM wt_digests")[0][0])
  end

  def test_a_304_removes_no_row
    $wt_response = tagged([{ "id" => 1, "title" => "a" }], "\"v1\"")
    WtPost.all { |r, e| }
    $wt_response = not_modified
    WtPost.all { |r, e| }
    assert_equal([1], post_ids)
    assert_equal([1], listed("/wt_posts"))
  end

  # A crash loses the DELETE of a row: the snapshot has the row, and
  # the server does not. The next index removes it.
  def test_a_row_that_came_back_with_an_old_snapshot_leaves_at_the_next_index
    $wt_response = tagged([{ "id" => 1, "title" => "a" }, { "id" => 2, "title" => "b" }], "\"v1\"")
    WtPost.all { |r, e| }
    $wt_response = tagged([{ "id" => 1, "title" => "a" }], "\"v2\"")
    got = nil
    WtPost.all { |r, e| got = r }
    assert_equal({ "If-None-Match" => "\"v1\"" }, $wt_headers[1])
    assert_equal([1], got.map { |p| p.id })
    assert_equal([1], post_ids)
  end

  def test_a_replaced_value_keeps_the_ids_of_the_paths
    $wt_response = tagged([{ "id" => 1, "title" => "a" }, { "id" => 2, "title" => "b" }], "\"index\"")
    WtPost.all { |r, e| }
    $wt_response = tagged({ "id" => 2, "title" => "changed" }, "\"show\"")
    WtPost.find(2) { |r, e| }
    assert_nil(etag_of("/wt_posts"))
    assert_equal([1, 2], listed("/wt_posts"))
    # The index drops the row 2. The path of find lists it still.
    $wt_response = ok([{ "id" => 1, "title" => "a" }])
    WtPost.all { |r, e| }
    assert_equal([1, 2], post_ids)
  end

  def test_an_overtaken_index_removes_no_row
    $wt_response = ok([{ "id" => 1, "title" => "a" }, { "id" => 2, "title" => "b" }])
    WtPost.all { |r, e| }
    $wt_hold = true
    WtPost.all { |posts, error| }
    $wt_response = ok({ "id" => 3, "title" => "c" })
    WtPost.create(title: "c") { |r, e| }
    $wt_held[0].call(ok([{ "id" => 1, "title" => "a" }]))
    WtPost.create(title: "c") { |r, e| }
    $wt_held[1].call(ok([{ "id" => 1, "title" => "a" }]))
    assert_equal([1, 2, 3], post_ids)
    # The created row joined the path. No response of a GET changed it.
    assert_equal([1, 2, 3], listed("/wt_posts"))
  end

  def test_find_with_404_or_410_deletes_the_replica_row
    $wt_response = tagged([{ "id" => 4, "title" => "x" }, { "id" => 5, "title" => "y" }], "\"v1\"")
    WtPost.all { |r, e| }
    $wt_response = tagged({ "id" => 4, "title" => "x" }, "\"f4\"")
    WtPost.find(4) { |r, e| }
    $wt_notified = 0
    $wt_response = Funicular::HTTP::Response.new(404, { "error" => "Not Found" })
    got = nil
    WtPost.find(4) { |post, error| got = [post, error] }
    # The index lists the row 4 still. The server says that it is gone.
    assert_equal([nil, "Not Found"], got)
    assert_equal([5], post_ids)
    assert_equal(1, $wt_notified)
    assert_nil(etag_of("/wt_posts/4"))
    assert_nil(listed("/wt_posts/4"))
    $wt_response = Funicular::HTTP::Response.new(410, nil)
    WtPost.find(5) { |post, error| }
    assert_equal([], post_ids)
  end

  def test_find_with_another_error_keeps_the_replica_row
    Funicular::DB.replica_upsert($wt_db, WtPost, { "id" => 4, "title" => "x" })
    $wt_response = Funicular::HTTP::Response.new(500, { "error" => "boom" })
    WtPost.find(4) { |post, error| }
    $wt_response = Funicular::HTTP::Response.new(0, { "error" => "network error" })
    WtPost.find(4) { |post, error| }
    assert_equal([4], post_ids)
  end

  def test_reload_with_404_deletes_the_replica_row
    Funicular::DB.replica_upsert($wt_db, WtPost, { "id" => 4, "title" => "x" })
    post = WtPost.local.find(4)
    $wt_response = Funicular::HTTP::Response.new(404, nil)
    got = :unset
    post.reload { |instance, error| got = instance }
    assert_nil(got)
    assert_equal([], post_ids)
  end

  # The id of the call is an id of the route, not of model_class: only
  # the rows that the path listed can go.
  def test_find_with_model_class_and_404_removes_the_rows_of_the_path_only
    Funicular::DB.replica_upsert($wt_db, WtPost, { "id" => 1, "title" => "the id of the call" })
    $wt_response = ok({ "id" => 30, "title" => "of the path" })
    WtDigest.find(1, model_class: WtPost) { |r, e| }
    assert_equal([1, 30], post_ids)
    $wt_response = Funicular::HTTP::Response.new(404, nil)
    WtDigest.find(1, model_class: WtPost) { |r, e| }
    assert_equal([1], post_ids)
  end

  def test_an_index_with_404_removes_the_rows_that_it_listed
    $wt_response = ok([{ "id" => 1, "title" => "a" }])
    WtPost.all { |r, e| }
    $wt_response = ok({ "id" => 2, "title" => "b" })
    WtPost.find(2) { |r, e| }
    $wt_response = Funicular::HTTP::Response.new(404, nil)
    got = :unset
    WtPost.all { |posts, error| got = posts }
    assert_nil(got)
    assert_equal([2], post_ids)
  end

  def test_update_with_404_or_410_deletes_the_replica_row
    Funicular::DB.replica_upsert($wt_db, WtPost, { "id" => 4, "title" => "x" })
    post = WtPost.local.find(4)
    $wt_response = Funicular::HTTP::Response.new(404, { "error" => "Not Found" })
    got = nil
    post.update(title: "y") { |updated, error| got = [updated, error] }
    assert_equal([nil, "Not Found"], got)
    assert_equal([], post_ids)
  end

  def test_update_with_another_error_keeps_the_replica_row
    Funicular::DB.replica_upsert($wt_db, WtPost, { "id" => 4, "title" => "x" })
    post = WtPost.local.find(4)
    $wt_response = Funicular::HTTP::Response.new(422, { "errors" => { "title" => ["is bad"] } })
    post.update(title: "y") { |updated, error| }
    assert_equal([4], post_ids)
  end

  # ---- a row of a create, and the path of its POST ----

  # The index and a create, then the server deletes the new row in
  # another way. The index is as it was before the create: without the
  # rule, its old ETag gets a 304 and the row stays for good.
  def test_a_created_row_joins_the_path_of_its_post_and_ends_the_etag
    $wt_response = tagged([{ "id" => 1, "title" => "a" }], "\"v1\"")
    WtPost.all { |r, e| }
    $wt_response = ok({ "id" => 8, "title" => "created" })
    WtPost.create(title: "created") { |r, e| }
    assert_equal([1, 8], listed("/wt_posts"))
    assert_nil(etag_of("/wt_posts"))

    $wt_response = tagged([{ "id" => 1, "title" => "a" }], "\"v1\"")
    WtPost.all { |r, e| }
    assert_nil($wt_headers.last)
    assert_equal([1], post_ids)
  end

  def test_a_created_row_joins_no_path_that_the_app_did_not_fetch
    $wt_response = tagged([{ "id" => 1, "title" => "a" }], "\"p1\"")
    WtPost.all(page: 1) { |r, e| }
    $wt_response = ok({ "id" => 8, "title" => "created" })
    WtPost.create(title: "created") { |r, e| }
    assert_nil(listed("/wt_posts"))
    assert_equal("\"p1\"", etag_of("/wt_posts?page=1"))
    assert_equal([1, 8], post_ids)
  end

  def test_a_row_created_twice_is_listed_once
    $wt_response = ok([{ "id" => 1, "title" => "a" }])
    WtPost.all { |r, e| }
    $wt_response = ok({ "id" => 1, "title" => "a" })
    WtPost.create(title: "a") { |r, e| }
    assert_equal([1], listed("/wt_posts"))
  end

  # ---- absorb as the response of a path ----

  def test_absorb_with_params_is_the_response_of_that_path
    $wt_response = ok([{ "id" => 1, "title" => "a" }, { "id" => 9, "title" => "gone" }])
    WtPost.all(tab: "a") { |r, e| }
    $wt_notified = 0
    WtPost.absorb([{ "id" => 1, "title" => "a" }, { "id" => 2, "title" => "b" }], tab: "a")
    assert_equal([1, 2], post_ids)
    assert_equal([1, 2], listed("/wt_posts?tab=a"))
    assert_equal(1, $wt_notified)
    assert_equal(1, $wt_calls.size)
    # No rows is a response too.
    WtPost.absorb([], tab: "a")
    assert_equal([], post_ids)
    # nil is nothing to absorb.
    WtPost.absorb([{ "id" => 1, "title" => "a" }], tab: "a")
    WtPost.absorb(nil, tab: "a")
    assert_equal([1], post_ids)
  end

  def test_absorb_with_an_empty_hash_is_the_whole_index
    $wt_response = ok([{ "id" => 1, "title" => "a" }, { "id" => 9, "title" => "gone" }])
    WtPost.all { |r, e| }
    WtPost.absorb([{ "id" => 1, "title" => "a" }], {})
    assert_equal([1], post_ids)
  end

  def test_absorb_without_params_removes_no_row
    $wt_response = ok([{ "id" => 1, "title" => "a" }, { "id" => 9, "title" => "kept" }])
    WtPost.all { |r, e| }
    WtPost.absorb([{ "id" => 1, "title" => "a" }])
    assert_equal([1, 9], post_ids)
    assert_equal([1, 9], listed("/wt_posts"))
  end

  def test_absorb_with_params_is_a_noop_without_a_replica
    WtSession.absorb([{ "id" => 3 }], tab: "a")
    WtBare.absorb([{ "id" => 3 }], {})
    assert_equal(0, $wt_calls.size)
  end

  def test_a_new_schema_ends_the_ids_of_the_paths
    $wt_response = ok([{ "id" => 1, "title" => "a" }])
    WtPost.all { |r, e| }
    Funicular::DB.store_meta($wt_db, Funicular::DB::REPLICA_FINGERPRINT_KEY, "old")
    Funicular::DB.build_replica_tables($wt_db, [WtPost, WtDigest])
    assert_nil(listed("/wt_posts"))
  end
end
