# Tests for Funicular::HTTP::Response#error? and #error_message.
class HttpResponseTest < Picotest::Test
  def response(status, data)
    Funicular::HTTP::Response.new(status, data)
  end

  def test_a_status_that_is_not_2xx_is_an_error
    assert_equal(true, response(500, nil).error?)
    assert_equal(true, response(422, { "errors" => {} }).error?)
    assert_equal(true, response(0, { "error" => "network error" }).error?)
    assert_equal(false, response(304, nil).error?)
  end

  def test_a_2xx_body_with_an_error_is_an_error
    assert_equal(true, response(200, { "error" => "no such board" }).error?)
    assert_equal(true, response(200, { "errors" => ["a", "b"] }).error?)
    assert_equal(true, response(200, { "errors" => { "title" => ["is blank"] } }).error?)
    assert_equal("no such board", response(200, { "error" => "no such board" }).error_message)
    assert_equal("a, b", response(200, { "errors" => ["a", "b"] }).error_message)
    assert_equal("title is blank", response(200, { "errors" => { "title" => ["is blank"] } }).error_message)
  end

  # A record may have an attribute named error or errors.
  def test_an_empty_value_is_no_error
    [nil, false, "", [], {}].each do |empty|
      assert_equal(false, response(200, { "id" => 1, "error" => empty }).error?)
      assert_equal(false, response(200, { "id" => 1, "errors" => empty }).error?)
      assert_nil(response(200, { "error" => empty, "errors" => empty }).error_message)
    end
  end

  def test_error_is_true_or_false
    assert_equal(true, response(200, { "error" => "x" }).error? == true)
    assert_equal(true, response(200, { "id" => 1 }).error? == false)
    assert_equal(true, response(200, [1, 2]).error? == false)
  end

  # An empty "error" does not hide what "errors" has.
  def test_an_empty_error_leaves_errors
    body = { "error" => "", "errors" => ["real"] }
    assert_equal(true, response(200, body).error?)
    assert_equal("real", response(200, body).error_message)
  end

  # An error always has a message.
  def test_a_status_error_with_no_message_in_the_body_has_the_status
    assert_equal("HTTP 500", response(500, { "error" => "" }).error_message)
    assert_equal("HTTP 500", response(500, "<html>We're sorry</html>").error_message)
    assert_equal("HTTP 404", response(404, nil).error_message)
    assert_equal("HTTP 403", response(403, {}).error_message)
    assert_equal("HTTP 502", response(502, { "message" => "bad gateway" }).error_message)
  end

  def test_a_status_error_with_a_message_in_the_body_keeps_it
    assert_equal("no such board", response(404, { "error" => "no such board" }).error_message)
    assert_equal("a, b", response(422, { "errors" => ["a", "b"] }).error_message)
  end

  def test_no_error_has_no_message
    assert_nil(response(200, { "id" => 1 }).error_message)
    assert_nil(response(200, "plain text").error_message)
    assert_nil(response(204, nil).error_message)
    assert_nil(response(304, nil).error_message)
  end

  def test_the_message_of_the_body_alone
    assert_nil(response(500, "<html></html>").__body_error_message)
    assert_equal("x", response(500, { "error" => "x" }).__body_error_message)
  end
end
