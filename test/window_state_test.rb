# The state that the server embeds in the page, read back as a Ruby Hash.
class WindowStateTest < Picotest::Test
  def setup
    JS.global.eval("globalThis.__windowBefore = globalThis.window;")
  end

  def teardown
    JS.global.eval(<<~'JS')
      if (globalThis.__windowBefore === undefined) delete globalThis.window;
      else delete globalThis.window.__FUNICULAR_STATE__;
      delete globalThis.__windowBefore;
    JS
  end

  def embed(state)
    JS.global.eval("(globalThis.window ||= {}).__FUNICULAR_STATE__ = #{state};")
  end

  def test_reads_the_embedded_state
    embed('{ "title": "caf\u00e9 \ud83d\ude00", "ids": [1, 2], "path": "a\\\\ud800" }')
    expected = { "title" => "café 😀", "ids" => [1, 2], "path" => "a\\ud800" }
    assert_equal(expected, Funicular.window_state)
  end

  # JavaScript strings may hold half of a surrogate pair, which JSON.stringify
  # writes as an escape that is no character.
  def test_replaces_half_of_a_surrogate_pair
    embed('{ "title": "x\ud800y", "list": ["\udc00", "\ud800\ud83d\ude00"], "k\udfff": 1 }')
    expected = {
      "title" => "x\u{FFFD}y",
      "list" => ["\u{FFFD}", "\u{FFFD}\u{1F600}"],
      "k\u{FFFD}" => 1
    }
    assert_equal(expected, Funicular.window_state)
  end
end
