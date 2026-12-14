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
end
