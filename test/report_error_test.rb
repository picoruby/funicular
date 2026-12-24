# Tests for Funicular.report_error: an exception goes to the standard
# error (console.error in a browser) with the place it came from. The
# reports of a component are in component_patch_test.rb, which has a DOM.
class ReportErrorTest < Picotest::Test
  # Stands in for $stderr and keeps what it gets.
  class Spy
    attr_reader :lines

    def initialize
      @lines = []
    end

    def puts(*args)
      args.each { |arg| @lines << arg.to_s }
      nil
    end
  end

  def setup
    @stderr = $stderr
    @spy = Spy.new
    $stderr = @spy
  end

  def teardown
    $stderr = @stderr
  end

  def test_an_error_goes_to_the_standard_error_with_its_place
    Funicular.report_error("the callback of GET /api/x", RuntimeError.new("boom"))
    assert_equal(["[Funicular] the callback of GET /api/x raised RuntimeError: boom"],
                 @spy.lines)
  end

  def test_report_error_never_raises
    $stderr = nil
    assert_equal(nil, Funicular.report_error("x", RuntimeError.new("boom")))
  end

  def test_a_component_error_is_reported_one_time
    error = RuntimeError.new("boom")
    Funicular.report_component_error("Inner", "render", error)
    Funicular.report_component_error("Outer", "mount", error)
    assert_equal(["[Funicular] Inner (render) raised RuntimeError: boom"], @spy.lines)
  end

  # The code of the callback of a request raised, in a handler that
  # started the request: the callback reports it, and the handler gets it.
  def test_an_error_is_reported_one_time_at_the_first_place
    error = RuntimeError.new("boom")
    Funicular.report_error("the callback of GET /api/x", error)
    Funicular.report_error("Page(proc) (onclick)", error)
    assert_equal(["[Funicular] the callback of GET /api/x raised RuntimeError: boom"], @spy.lines)
  end

  # component_mounted waited for the request: the mount of the component
  # gets the exception of the callback after the callback reported it.
  def test_a_component_does_not_report_again_what_a_callback_reported
    error = RuntimeError.new("boom")
    Funicular.report_error("the callback of GET /api/x", error)
    Funicular.report_component_error("Page", "mount", error)
    assert_equal(["[Funicular] the callback of GET /api/x raised RuntimeError: boom"], @spy.lines)
    assert_equal("the callback of GET /api/x", Funicular.error_place(error))
  end

  def test_another_error_is_reported_again
    Funicular.report_error("a", RuntimeError.new("one"))
    Funicular.report_error("a", RuntimeError.new("two"))
    assert_equal(2, @spy.lines.length)
    assert_equal(nil, Funicular.error_place(RuntimeError.new("three")))
  end
end
