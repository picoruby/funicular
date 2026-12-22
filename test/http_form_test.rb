# Tests for a FormData request body (Funicular::HTTP with form:) and for
# Funicular::FileUpload.upload_with_formdata, which sends through it.
#
# A fake fetch records what it got and answers by the path. Node has
# FormData, Blob and Response of its own.
class HttpFormTest < Picotest::Test
  FAKE_FETCH = <<~'FUNICULAR_FAKE_FETCH'
    (function () {
      // JS.document takes an instance of the global Document, and looks
      // for it only when a global Element exists too.
      globalThis.Element = class Element {};
      globalThis.Document = class Document {
        querySelector(selector) {
          if (selector !== 'meta[name="csrf-token"]') return null;
          return { getAttribute: function () { return 'csrf-token-1'; } };
        }
      };
      globalThis.document = new Document();
      globalThis.lastFetch = null;
      globalThis.fetch = function (url, options) {
        const body = options.body;
        const record = {
          url: url,
          method: options.method,
          credentials: options.credentials,
          headers: Object.assign({}, options.headers || {}),
          isForm: body instanceof FormData,
          json: typeof body === 'string' ? body : null,
          entries: []
        };
        if (record.isForm) {
          for (const pair of body.entries()) {
            const value = pair[1];
            record.entries.push([pair[0],
              typeof value === 'string' ? value : 'file:' + value.name + ':' + value.size]);
          }
        }
        globalThis.lastFetch = record;
        const json = function (status, data) {
          return new Response(JSON.stringify(data), { status: status });
        };
        if (url === '/down') return Promise.reject(new TypeError('Failed to fetch'));
        if (url === '/invalid') return Promise.resolve(json(422, { errors: { title: ['is blank'] } }));
        if (url === '/html500') return Promise.resolve(new Response('<html>oops</html>', { status: 500 }));
        if (url === '/empty') return Promise.resolve(new Response(null, { status: 204 }));
        if (url === '/big') return Promise.resolve(new Response(new Uint8Array(17000000), { status: 200 }));
        // 60 ms: the Node runner ends a run in which no task ran for
        // about 100 ms.
        if (url === '/slow') {
          return new Promise(function (resolve) {
            setTimeout(function () { resolve(json(200, { slow: true })); }, 60);
          });
        }
        return Promise.resolve(json(201, { id: 7 }));
      };
    })();
  FUNICULAR_FAKE_FETCH

  def setup
    JS.global.eval(FAKE_FETCH)
  end

  def last_fetch
    JSON.parse(JS.global.eval("JSON.stringify(globalThis.lastFetch)").to_s)
  end

  def blob(text)
    JS.global.eval("new Blob([#{JSON.generate(text)}])")
  end

  def file(text, name)
    JS.global.eval("new File([#{JSON.generate(text)}], #{JSON.generate(name)})")
  end

  # ---- Funicular::HTTP with form: ----

  def test_post_with_form_sends_a_form_data_body
    response = nil
    Funicular::HTTP.post("/docs", form: { title: "Plan", pages: 3, draft: false,
                                          note: nil, file: file("abc", "a.pdf") }) do |r|
      response = r
    end

    sent = last_fetch
    assert_equal(true, sent["isForm"])
    assert_equal("POST", sent["method"])
    assert_equal("include", sent["credentials"])
    # nil is not sent; the others are text, and the file stays a file.
    assert_equal([["title", "Plan"], ["pages", "3"], ["draft", "false"],
                  ["file", "file:a.pdf:3"]], sent["entries"])
    assert_equal("csrf-token-1", sent["headers"]["X-CSRF-Token"])
    # The browser writes the multipart Content-Type with its boundary.
    assert_equal(nil, sent["headers"]["Content-Type"])
    assert_equal(201, response.status)
    assert_equal(false, response.error? ? true : false)
    assert_equal({ "id" => 7 }, response.data)
  end

  def test_form_keys_follow_the_rails_parameter_names
    Funicular::HTTP.patch("/docs/1", form: {
      doc: { title: "Plan", meta: { lang: "ja" } },
      tags: ["a", "b"],
      files: [blob("x"), blob("yz")]
    }) { |r| }

    sent = last_fetch
    assert_equal("PATCH", sent["method"])
    assert_equal([["doc[title]", "Plan"], ["doc[meta][lang]", "ja"],
                  ["tags[]", "a"], ["tags[]", "b"],
                  ["files[]", "file:blob:1"], ["files[]", "file:blob:2"]], sent["entries"])
  end

  def test_a_form_data_object_goes_as_the_body
    data = JS.global[:FormData].new
    data.append("title", "by hand")
    response = nil
    Funicular::HTTP.put("/docs/1", data) { |r| response = r }

    sent = last_fetch
    assert_equal(true, sent["isForm"])
    assert_equal("PUT", sent["method"])
    assert_equal([["title", "by hand"]], sent["entries"])
    assert_equal(nil, sent["headers"]["Content-Type"])
    assert_equal(201, response.status)
  end

  def test_a_hash_body_is_still_json
    Funicular::HTTP.post("/docs", { title: "Plan" }) { |r| }

    sent = last_fetch
    assert_equal(false, sent["isForm"])
    assert_equal("application/json", sent["headers"]["Content-Type"])
    assert_equal({ "title" => "Plan" }, JSON.parse(sent["json"]))
  end

  def test_form_response_with_an_error_status
    response = nil
    Funicular::HTTP.post("/invalid", form: { title: "" }) { |r| response = r }

    assert_equal(422, response.status)
    assert_equal(true, response.error? ? true : false)
    assert_equal("title is blank", response.error_message)
  end

  def test_form_request_that_fails_settles_once_with_a_network_error
    calls = 0
    response = nil
    Funicular::HTTP.post("/down", form: { title: "x" }) do |r|
      calls += 1
      response = r
    end

    assert_equal(1, calls)
    assert_equal(0, response.status)
    assert_equal(true, response.error_message.include?("network error"))
  end

  # The task waits for the response; no poll, no time limit of its own.
  def test_form_request_waits_for_a_slow_response
    response = nil
    Funicular::HTTP.post("/slow", form: { title: "x" }) { |r| response = r }

    assert_equal({ "slow" => true }, response.data)
  end

  # ---- a body the VM cannot hold ----

  # The test build limits a String to 16 MiB. Past it the request settles
  # with an error; the VM aborted here.
  def test_response_body_past_the_string_limit_settles_with_an_error
    response = nil
    Funicular::HTTP.get("/big") { |r| response = r }

    assert_equal(0, response.status)
    assert_equal(true, response.error_message.include?("string too long"))

    Funicular::HTTP.get("/docs") { |r| response = r }
    assert_equal({ "id" => 7 }, response.data)
  end

  # ---- Funicular::FileUpload ----

  def test_upload_with_formdata_sends_fields_and_the_file
    result = nil
    Funicular::FileUpload.upload_with_formdata(
      "/users/1",
      fields: { display_name: "Hana", age: 30 },
      file_field: "avatar",
      file: file("png-bytes", "me.png")
    ) { |data| result = data }

    sent = last_fetch
    assert_equal("PATCH", sent["method"])
    assert_equal([["display_name", "Hana"], ["age", "30"],
                  ["avatar", "file:me.png:9"]], sent["entries"])
    assert_equal("csrf-token-1", sent["headers"]["X-CSRF-Token"])
    assert_equal({ "id" => 7 }, result)
  end

  def test_upload_with_formdata_takes_a_method_and_no_file
    result = nil
    Funicular::FileUpload.upload_with_formdata("/docs", fields: { title: "x" }, method: "post") do |data|
      result = data
    end

    sent = last_fetch
    assert_equal("POST", sent["method"])
    assert_equal([["title", "x"]], sent["entries"])
    assert_equal({ "id" => 7 }, result)
  end

  def test_upload_with_formdata_waits_past_a_slow_response
    result = nil
    Funicular::FileUpload.upload_with_formdata("/slow", fields: {}) { |data| result = data }

    assert_equal({ "slow" => true }, result)
  end

  def test_upload_with_formdata_reports_a_failure_under_the_error_key
    result = nil
    Funicular::FileUpload.upload_with_formdata("/down", fields: {}) { |data| result = data }
    assert_equal(true, result["error"].include?("network error"))

    # The body of an error response stays, as before.
    Funicular::FileUpload.upload_with_formdata("/invalid", fields: {}) { |data| result = data }
    assert_equal({ "title" => ["is blank"] }, result["errors"])

    # An error status with no JSON body had no trace of the status.
    Funicular::FileUpload.upload_with_formdata("/html500", fields: {}) { |data| result = data }
    assert_equal("HTTP 500", result["error"])
  end

  def test_upload_with_formdata_gives_an_empty_hash_for_an_empty_body
    result = nil
    Funicular::FileUpload.upload_with_formdata("/empty", fields: {}) { |data| result = data }

    assert_equal({}, result)
  end

  def test_mount_is_kept_and_does_nothing
    assert_equal(nil, Funicular::FileUpload.mount)
  end

  # --- an exception of the callback on the console -----------------------

  # Stands in for $stderr and keeps what it gets.
  class StderrSpy
    attr_reader :lines

    def initialize
      @lines = []
    end

    def puts(line)
      @lines << line
      nil
    end
  end

  def callback_raises(error)
    stderr = $stderr
    spy = StderrSpy.new
    $stderr = spy
    raised = nil
    begin
      Funicular::HTTP.get("/item") { |_response| raise error }
    rescue => e
      raised = e
    end
    [spy.lines, raised]
  ensure
    $stderr = stderr
  end

  def test_an_exception_of_the_callback_is_one_line_on_the_console
    error = RuntimeError.new("callback broken")
    lines, raised = callback_raises(error)
    assert_equal(true, raised.equal?(error))
    assert_equal(["[Funicular] the callback of GET /item raised RuntimeError: callback broken"], lines)
  end

  def test_an_exception_that_a_component_reported_is_not_reported_again
    error = RuntimeError.new("render broken")
    stderr = $stderr
    $stderr = StderrSpy.new
    begin
      # A render in the callback raised, and its component said so.
      Funicular.report_component_error(HttpFormTest, "render", error)
    ensure
      $stderr = stderr
    end
    lines, raised = callback_raises(error)
    assert_equal(true, raised.equal?(error))
    assert_equal([], lines)
  end
end
