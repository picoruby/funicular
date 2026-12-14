# frozen_string_literal: true

require "fileutils"
require "tmpdir"

require "test_helper"
require_relative "support/rails_stub"
require "funicular/middleware"

# Exercises the development-only recompile middleware: when it decides to
# recompile (env + source dir presence + the signature of the sources), the
# compiling/last_signature guard state machine, and that a compiler failure is
# swallowed so the request still passes through and is not tried again until
# a source changes. The real mrbc spawn is stubbed out.
class MiddlewareTest < Minitest::Test
  def setup
    Rails.reset_stub!
    Rails.env_name = "development"
    Funicular::Middleware.reset!
    @downstream_calls = 0
    @app = ->(env) { @downstream_calls += 1; [200, {}, ["ok"]] }
  end

  def teardown
    Rails.reset_stub!
    Funicular::Middleware.reset!
  end

  # Builds an app dir with one source file and points Rails.root at it.
  def with_app
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "app", "funicular"))
      File.write(File.join(dir, "app", "funicular", "home_component.rb"), "# c\n")
      Rails.root = Pathname(dir)
      yield dir
    end
  end

  # A compiler double whose #compile just records that it ran.
  def recording_compiler
    compiler = Object.new
    compiler.define_singleton_method(:compiled?) { @compiled ||= false }
    compiler.define_singleton_method(:compile) { @compiled = true }
    compiler
  end

  # Minitest 6 dropped Object#stub, so swap Compiler.new by hand. `replacement`
  # is returned as the compiler, unless it's callable, in which case it's
  # invoked with the constructor args (used to assert "never compiled").
  def stub_compiler_new(replacement)
    original = Funicular::Compiler.method(:new)
    Funicular::Compiler.define_singleton_method(:new) do |*args, **kwargs|
      replacement.respond_to?(:call) ? replacement.call(*args, **kwargs) : replacement
    end
    yield
  ensure
    Funicular::Compiler.singleton_class.send(:remove_method, :new)
    Funicular::Compiler.define_singleton_method(:new, original)
  end

  def test_passes_request_through_downstream
    with_app do
      stub_compiler_new(recording_compiler) do
        status, _headers, body = Funicular::Middleware.new(@app).call({})
        assert_equal 200, status
        assert_equal ["ok"], body
      end
    end
    assert_equal 1, @downstream_calls
  end

  def test_skips_recompile_outside_development
    Rails.env_name = "production"
    with_app do
      stub_compiler_new(->(*) { flunk "should not compile in production" }) do
        Funicular::Middleware.new(@app).call({})
      end
    end
    assert_nil Funicular::Middleware.last_signature
  end

  def test_skips_recompile_when_source_dir_absent
    Dir.mktmpdir do |dir|
      Rails.root = Pathname(dir) # no app/funicular
      stub_compiler_new(->(*) { flunk "should not compile without sources" }) do
        Funicular::Middleware.new(@app).call({})
      end
      assert_nil Funicular::Middleware.last_signature
    end
  end

  def test_compiles_and_records_the_signature_on_first_request
    with_app do
      compiler = recording_compiler
      stub_compiler_new(compiler) do
        Funicular::Middleware.new(@app).call({})
      end
      assert compiler.compiled?, "expected the compiler to run"
      refute_nil Funicular::Middleware.last_signature
      refute Funicular::Middleware.compiling, "compiling flag must be cleared"
    end
  end

  def test_skips_recompile_when_sources_unchanged
    with_app do
      stub_compiler_new(recording_compiler) do
        Funicular::Middleware.new(@app).call({})
      end
      stub_compiler_new(->(*) { flunk "should not recompile unchanged sources" }) do
        Funicular::Middleware.new(@app).call({})
      end
    end
  end

  # A compiler double that counts its runs and always fails.
  def failing_compiler(runs)
    compiler = Object.new
    compiler.define_singleton_method(:compile) do
      runs << true
      raise "mrbc boom"
    end
    compiler
  end

  def test_a_failed_compile_is_not_tried_again_for_the_same_sources
    with_app do
      runs = []
      stub_compiler_new(failing_compiler(runs)) do
        3.times { Funicular::Middleware.new(@app).call({}) }
      end
      assert_equal 1, runs.size
    end
    assert_equal 3, @downstream_calls
  end

  def test_the_last_error_is_there_until_a_compile_passes
    with_app do |dir|
      runs = []
      stub_compiler_new(failing_compiler(runs)) do
        Funicular::Middleware.new(@app).call({})
      end
      assert_equal "mrbc boom", Funicular::Middleware.last_error.message

      source = File.join(dir, "app", "funicular", "home_component.rb")
      File.utime(Time.now + 60, Time.now + 60, source)
      stub_compiler_new(recording_compiler) do
        Funicular::Middleware.new(@app).call({})
      end
      assert_nil Funicular::Middleware.last_error
    end
  end

  def test_a_failed_compile_is_tried_again_when_a_source_changes
    with_app do |dir|
      runs = []
      stub_compiler_new(failing_compiler(runs)) do
        Funicular::Middleware.new(@app).call({})
        source = File.join(dir, "app", "funicular", "home_component.rb")
        File.utime(Time.now + 60, Time.now + 60, source)
        Funicular::Middleware.new(@app).call({})
      end
      assert_equal 2, runs.size
    end
  end

  def test_a_deleted_source_file_recompiles
    with_app do |dir|
      old = File.join(dir, "app", "funicular", "old_component.rb")
      File.write(old, "# old\n")
      # The file that stays is the newest one, so the newest mtime alone
      # does not show that a file went away.
      File.utime(Time.now - 60, Time.now - 60, old)
      first = recording_compiler
      stub_compiler_new(first) { Funicular::Middleware.new(@app).call({}) }
      File.delete(old)
      second = recording_compiler
      stub_compiler_new(second) { Funicular::Middleware.new(@app).call({}) }
      assert second.compiled?, "expected a compile after a source file was deleted"
    end
  end

  def with_sweeper
    swept = []
    sweeper = Object.new
    sweeper.define_singleton_method(:execute) { swept << true }
    load_path = Struct.new(:cache_sweeper).new(sweeper)
    assets = Struct.new(:load_path).new(load_path)
    Rails.application = Struct.new(:assets).new(assets)
    yield swept
  end

  def test_an_output_written_outside_the_middleware_sweeps_the_cache
    with_sweeper do |swept|
      with_app do |dir|
        runs = []
        stub_compiler_new(failing_compiler(runs)) do
          Funicular::Middleware.new(@app).call({})
          assert_empty swept, "a failed compile leaves the cache alone"
          # A compile by hand writes app.mrb.
          output = File.join(dir, "app", "assets", "builds", "app.mrb")
          FileUtils.mkdir_p(File.dirname(output))
          File.write(output, "RITE")
          Funicular::Middleware.new(@app).call({})
          Funicular::Middleware.new(@app).call({})
        end
        assert_equal 1, runs.size
        assert_equal [true], swept, "expected one sweep for the new app.mrb"
      end
    end
  end

  def test_compiler_failure_is_swallowed_and_request_continues
    with_app do
      exploding = Object.new
      exploding.define_singleton_method(:compile) { raise "mrbc boom" }
      stub_compiler_new(exploding) do
        status, = Funicular::Middleware.new(@app).call({})
        assert_equal 200, status
      end
      # Failure path must still clear the compiling guard.
      refute Funicular::Middleware.compiling
    end
    assert_equal 1, @downstream_calls
  end

  def test_successful_compile_sweeps_the_asset_pipeline_cache
    swept = []
    sweeper = Object.new
    sweeper.define_singleton_method(:execute) { swept << true }
    # Struct doubles mirror the Propshaft chain the middleware walks; their
    # respond_to? answers true for each member, matching the real objects.
    load_path = Struct.new(:cache_sweeper).new(sweeper)
    assets = Struct.new(:load_path).new(load_path)
    Rails.application = Struct.new(:assets).new(assets)

    with_app do
      stub_compiler_new(recording_compiler) do
        Funicular::Middleware.new(@app).call({})
      end
    end

    assert_equal [true], swept, "expected the Propshaft cache sweeper to run"
  end

  def test_reset_clears_class_state
    Funicular::Middleware.last_signature = [["a.rb"], Time.now]
    Funicular::Middleware.last_output_mtime = Time.now
    Funicular::Middleware.compiling = true
    Funicular::Middleware.reset!
    assert_nil Funicular::Middleware.last_signature
    assert_nil Funicular::Middleware.last_output_mtime
    refute Funicular::Middleware.compiling
    assert_instance_of Mutex, Funicular::Middleware.mutex
  end
end
