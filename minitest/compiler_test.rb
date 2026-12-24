# frozen_string_literal: true

require "fileutils"
require "tmpdir"

require "test_helper"
require_relative "support/rails_stub"

# Exercises the environment-independent parts of Funicular::Compiler: the
# source-file discovery/ordering (shared with the SSR runtime), the `node`
# executable lookup, and the vendored-mrbc availability guard. The actual
# spawn of mrbc via Node is integration-only and not covered here.
class CompilerTest < Minitest::Test
  def make_compiler(source_dir: "/tmp/app", output_file: "/tmp/out.mrb", **opts)
    Funicular::Compiler.new(source_dir: source_dir, output_file: output_file, **opts)
  end

  # --- source_files ordering -------------------------------------------

  def test_source_files_orders_models_stores_components_then_initializers
    Dir.mktmpdir do |dir|
      %w[models stores components].each { |d| FileUtils.mkdir_p(File.join(dir, d)) }
      File.write(File.join(dir, "models", "b_model.rb"), "")
      File.write(File.join(dir, "models", "a_model.rb"), "")
      File.write(File.join(dir, "stores", "s_store.rb"), "")
      File.write(File.join(dir, "components", "c_component.rb"), "")
      File.write(File.join(dir, "app_initializer.rb"), "")
      File.write(File.join(dir, "initializer.rb"), "")

      files = Funicular::Compiler.source_files(dir).map { |f| f.sub("#{dir}/", "") }

      assert_equal(
        [
          "models/a_model.rb",
          "models/b_model.rb",
          "stores/s_store.rb",
          "components/c_component.rb",
          "app_initializer.rb",
          "initializer.rb"
        ],
        files
      )
    end
  end

  def test_source_files_recurses_into_subdirectories
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "components", "nested"))
      File.write(File.join(dir, "components", "nested", "deep_component.rb"), "")

      files = Funicular::Compiler.source_files(dir)

      assert_equal 1, files.size
      assert_match %r{components/nested/deep_component\.rb\z}, files.first
    end
  end

  def test_source_files_empty_for_missing_directory
    assert_equal [], Funicular::Compiler.source_files("/no/such/dir")
  end

  # --- a file comes after the files its class bodies need --------------

  # Writes +sources+ (path under app/funicular => source) and gives the
  # ordered paths and the circles, both without the directory.
  def ordered_sources(sources)
    Dir.mktmpdir do |dir|
      sources.each do |path, source|
        FileUtils.mkdir_p(File.dirname(File.join(dir, path)))
        File.write(File.join(dir, path), source)
      end
      strip = ->(file) { file.sub("#{dir}/", "") }
      files = Funicular::Compiler.source_files(dir).map(&strip)
      cycles = Funicular::Compiler.source_file_cycles(dir).map { |cycle| cycle.map(&strip) }
      return [files, cycles]
    end
  end

  def test_a_superclass_in_a_later_directory_loads_first
    files, cycles = ordered_sources(
      "components/docs/panel.rb" => "class Panel < RequestPanel\nend\n",
      "components/requests/request_panel.rb" => "class RequestPanel < Funicular::Component\nend\n",
      "components/app.rb" => "class App < Funicular::Component\nend\n"
    )

    assert_equal(
      ["components/app.rb", "components/requests/request_panel.rb", "components/docs/panel.rb"],
      files
    )
    assert_equal [], cycles
  end

  def test_an_order_that_loads_today_does_not_change
    files, = ordered_sources(
      "components/a_base.rb" => "class ABase < Funicular::Component\nend\n",
      "components/b_child.rb" => "class BChild < ABase\n  def render\n    component(ZLast)\n  end\nend\n",
      "components/z_last.rb" => "class ZLast < ABase\nend\n"
    )

    assert_equal ["components/a_base.rb", "components/b_child.rb", "components/z_last.rb"], files
  end

  def test_an_included_module_loads_first
    files, = ordered_sources(
      "components/a_list.rb" => "class AList < Funicular::Component\n  include Sortable\n  extend ::Named\nend\n",
      "components/concerns/named.rb" => "module Named\nend\n",
      "components/concerns/sortable.rb" => "module Sortable\nend\n"
    )

    assert_equal(
      ["components/concerns/named.rb", "components/concerns/sortable.rb", "components/a_list.rb"],
      files
    )
  end

  def test_a_name_is_read_in_its_scopes_from_the_inside
    files, = ordered_sources(
      "components/docs/panel.rb" => "module Docs\n  class Panel < Base\n  end\nend\n",
      "components/docs/z_base.rb" => "module Docs\n  class Base < Funicular::Component\n  end\nend\n",
      "components/base.rb" => "class Base < Funicular::Component\nend\n"
    )

    assert_equal ["components/base.rb", "components/docs/z_base.rb", "components/docs/panel.rb"], files
  end

  def test_a_chain_of_superclasses_loads_from_the_root
    files, = ordered_sources(
      "models/a.rb" => "class A < B\nend\n",
      "models/b.rb" => "class B < C\nend\n",
      "models/c.rb" => "class C < Funicular::Model\nend\n"
    )

    assert_equal ["models/c.rb", "models/b.rb", "models/a.rb"], files
  end

  def test_the_groups_stay_apart
    files, = ordered_sources(
      "models/post.rb" => "class Post < Shared\nend\n",
      "components/shared.rb" => "class Shared < Funicular::Component\nend\n"
    )

    assert_equal ["models/post.rb", "components/shared.rb"], files
  end

  def test_files_that_need_each_other_are_a_circle
    files, cycles = ordered_sources(
      "components/a.rb" => "class A < B\nend\nclass C < Funicular::Component\nend\n",
      "components/b.rb" => "class B < C\nend\n"
    )

    assert_equal ["components/a.rb", "components/b.rb"], files.sort
    assert_equal [["components/a.rb", "components/b.rb"]], cycles
  end

  def test_a_file_with_a_syntax_error_keeps_its_place
    files, = ordered_sources(
      "components/a.rb" => "class A < B\n",
      "components/b.rb" => "class B < Funicular::Component\nend\n"
    )

    assert_equal ["components/a.rb", "components/b.rb"], files
  end

  # --- node executable lookup ------------------------------------------

  def test_node_command_prefers_node_env_var
    original = ENV["NODE"]
    ENV["NODE"] = "/custom/bin/node"
    assert_equal "/custom/bin/node", make_compiler.send(:node_command)
  ensure
    ENV["NODE"] = original
  end

  def test_which_finds_executable_on_path
    Dir.mktmpdir do |dir|
      exe = File.join(dir, "faketool")
      File.write(exe, "#!/bin/sh\n")
      File.chmod(0o755, exe)

      original = ENV["PATH"]
      ENV["PATH"] = dir
      assert_equal exe, make_compiler.send(:which, "faketool")
      assert_nil make_compiler.send(:which, "does_not_exist_tool")
    ensure
      ENV["PATH"] = original
    end
  end

  # --- availability guard ----------------------------------------------

  def test_compile_raises_when_vendored_mrbc_missing
    skip "vendored mrbc present in this checkout" if File.exist?(Funicular::Compiler::MRBC_JS)

    error = assert_raises(Funicular::Compiler::MrbcMissingError) { make_compiler.compile }
    assert_includes error.message, "Vendored mrbc not found"
  end

  def test_prepend_source_files_are_coerced_to_strings
    compiler = make_compiler(prepend_source_files: [Pathname.new("/a.rb"), :b])
    assert_equal ["/a.rb", "b"], compiler.prepend_source_files
  end

  # --- source gathering (writes the FUNICULAR_ENV temp file) -----------

  def test_gather_source_files_prepends_extras_and_writes_env_file
    Rails.reset_stub!
    Rails.env_name = "test"
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "components"))
      File.write(File.join(dir, "components", "a_component.rb"), "")
      output = File.join(dir, "build", "app.mrb")

      compiler = make_compiler(source_dir: dir, output_file: output,
                               prepend_source_files: ["/plugin/x.rb"])
      compiler.send(:gather_source_files)

      gathered = compiler.instance_variable_get(:@source_files)
      assert_equal "/plugin/x.rb", gathered.first
      assert(gathered.any? { |f| f.end_with?("a_component.rb") })

      env_file = compiler.instance_variable_get(:@env_file)
      assert_match(/FUNICULAR_ENV.*test/, File.read(env_file))
    ensure
      Rails.reset_stub!
    end
  end

  def test_gather_source_files_raises_without_ruby_files
    Dir.mktmpdir do |dir|
      compiler = make_compiler(source_dir: dir, output_file: File.join(dir, "out.mrb"))
      error = assert_raises(RuntimeError) { compiler.send(:gather_source_files) }
      assert_includes error.message, "No Ruby files found"
    end
  end

  # --- built-in name collisions ----------------------------------------

  BUILTINS = {
    "Task" => ["class", "Object"],
    "File" => ["class", "IO"],
    "Machine" => ["module", nil]
  }.freeze

  def collisions_in(source)
    Dir.mktmpdir do |dir|
      file = File.join(dir, "a.rb")
      File.write(file, source)
      Funicular::Compiler.builtin_collisions([file], BUILTINS).map { |m| m.sub("#{dir}/", "") }
    end
  end

  def test_builtin_constants_reads_the_vendored_list
    table = Funicular::Compiler.builtin_constants
    skip "no vendored list in this checkout" if table.empty?

    assert_equal ["class", "Object"], table["Task"]
    assert_equal ["class", "IO"], table["File"]
    assert_equal "module", table["Kernel"].first
    assert_equal ["class", nil], table["BasicObject"]
  end

  def test_builtin_constants_is_empty_without_the_list
    assert_empty Funicular::Compiler.builtin_constants("/does/not/exist")
  end

  def test_class_with_a_builtin_name_and_another_superclass_is_a_collision
    problems = collisions_in("# a model\nclass Task < Funicular::Model\nend\n")

    assert_equal 1, problems.size
    assert_includes problems.first, "a.rb:2: class Task < Funicular::Model"
    assert_includes problems.first, "superclass Object"
  end

  def test_kind_mismatch_is_a_collision
    assert_includes collisions_in("module Task\nend\n").first, "built-in class"
    assert_includes collisions_in("class Machine\nend\n").first, "built-in module"
  end

  def test_opening_a_builtin_again_is_not_a_collision
    assert_empty collisions_in("class Task\nend\n")
    assert_empty collisions_in("class Task < Object\nend\n")
    assert_empty collisions_in("class ::File < ::IO\nend\n")
    assert_empty collisions_in("module Machine\nend\n")
  end

  def test_other_names_and_nested_definitions_are_not_collisions
    assert_empty collisions_in("class TaskItem < Funicular::Model\nend\n")
    assert_empty collisions_in("module MyApp\n  class Task < Funicular::Model\n  end\nend\n")
    assert_empty collisions_in("class MyApp::Task < Funicular::Model\nend\n")
  end

  def test_file_with_a_syntax_error_is_left_to_mrbc
    assert_empty collisions_in("class Task < Funicular::Model\n")
  end

  def test_check_raises_with_every_collision_and_the_way_out
    Rails.reset_stub!
    Rails.env_name = "test"
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "models"))
      File.write(File.join(dir, "models", "task.rb"), "class Task < Funicular::Model\nend\n")
      File.write(File.join(dir, "models", "thread.rb"), "class Thread < Funicular::Model\nend\n")
      compiler = make_compiler(source_dir: dir, output_file: File.join(dir, "build", "app.mrb"))
      compiler.send(:gather_source_files)
      skip "no vendored list in this checkout" if Funicular::Compiler.builtin_constants.empty?

      error = assert_raises(Funicular::Compiler::BuiltinCollisionError) do
        compiler.send(:check_builtin_collisions!)
      end
      assert_includes error.message, "models/task.rb:1: class Task < Funicular::Model"
      assert_includes error.message, "models/thread.rb:1: class Thread < Funicular::Model"
      assert_includes error.message, "table_name"
      # The temp file of gather_source_files does not stay behind.
      refute File.exist?(compiler.instance_variable_get(:@env_file))
    ensure
      Rails.reset_stub!
    end
  end

  # --- compile_to_mrb (spawns the mrbc command) ------------------------
  #
  # `true`/`false` stand in for `node mrbc.js ...`: both ignore their argv, so
  # the exit status alone drives the success/failure branches without needing a
  # real Node/WASM toolchain.

  def prepared_compiler(dir, node:, debug_mode: false)
    src = File.join(dir, "a.rb")
    File.write(src, "")
    compiler = make_compiler(source_dir: dir, output_file: File.join(dir, "out.mrb"),
                             debug_mode: debug_mode)
    compiler.instance_variable_set(:@node_command, node)
    compiler.instance_variable_set(:@source_files, [src])
    compiler.instance_variable_set(:@env_file, nil)
    compiler
  end

  def test_compile_to_mrb_succeeds_when_command_exits_zero
    Dir.mktmpdir do |dir|
      compiler = prepared_compiler(dir, node: "/bin/true", debug_mode: true)
      out, = capture_io { compiler.send(:compile_to_mrb) }
      assert_includes out, "Successfully compiled"
      assert_includes out, "Debug mode: true"
    end
  end

  def test_compile_to_mrb_raises_when_command_fails
    Dir.mktmpdir do |dir|
      compiler = prepared_compiler(dir, node: "/bin/false")
      error = nil
      capture_io do
        error = assert_raises(RuntimeError) { compiler.send(:compile_to_mrb) }
      end
      assert_includes error.message, "Failed to compile with mrbc"
    end
  end

  def test_a_failed_compile_keeps_what_mrbc_wrote
    Dir.mktmpdir do |dir|
      command = File.join(dir, "fake_node")
      File.write(command, <<~SH)
        #!/bin/sh
        echo "a.rb:3:7: unexpected 'end'"
        echo "to the standard error too" >&2
        exit 1
      SH
      File.chmod(0o755, command)
      compiler = prepared_compiler(dir, node: command)
      error = nil
      out, = capture_io do
        error = assert_raises(Funicular::CompileError) { compiler.send(:compile_to_mrb) }
      end
      assert_includes error.message, "Failed to compile with mrbc"
      assert_includes error.output, "a.rb:3:7: unexpected 'end'"
      assert_includes error.output, "to the standard error too"
      # The log has it as before.
      assert_includes out, "a.rb:3:7: unexpected 'end'"
    end
  end

  def test_a_command_that_does_not_start_is_a_compile_error
    Dir.mktmpdir do |dir|
      compiler = prepared_compiler(dir, node: File.join(dir, "no_such_node"))
      error = nil
      capture_io do
        error = assert_raises(Funicular::CompileError) { compiler.send(:compile_to_mrb) }
      end
      assert_includes error.message, "Failed to compile with mrbc"
      assert_equal "", error.output
    end
  end

  def test_compile_to_mrb_deletes_env_file_unless_kept
    Dir.mktmpdir do |dir|
      compiler = prepared_compiler(dir, node: "/bin/true")
      env_file = File.join(dir, "out.mrb.env.rb")
      File.write(env_file, "ENV['FUNICULAR_ENV'] = 'test'\n")
      compiler.instance_variable_set(:@env_file, env_file)

      capture_io { compiler.send(:compile_to_mrb) }
      refute File.exist?(env_file), "temp env file should be removed"
    end
  end

  # --- the paths mrbc gets ----------------------------------------------

  def test_short_path_is_relative_below_the_base
    assert_equal "app/funicular/a.rb",
                 Funicular::Compiler.short_path("/srv/app/app/funicular/a.rb", "/srv/app")
  end

  def test_short_path_stays_absolute_when_relative_is_longer
    assert_equal "/gems/plugin/x.rb",
                 Funicular::Compiler.short_path("/gems/plugin/x.rb", "/srv/a/b/c/d/e/f/g")
  end

  def test_short_path_never_starts_with_a_dash
    assert_equal "./-x.rb", Funicular::Compiler.short_path("/srv/app/-x.rb", "/srv/app")
  end

  # A stand-in for `node` that records where it runs and what it gets.
  def recording_command(dir)
    command = File.join(dir, "fake_node")
    File.write(command, <<~SH)
      #!/bin/sh
      pwd > "#{dir}/pwd.txt"
      printf '%s\\n' "$@" > "#{dir}/argv.txt"
    SH
    File.chmod(0o755, command)
    command
  end

  def test_mrbc_runs_in_the_source_directory_with_relative_paths
    Dir.mktmpdir do |dir|
      dir = File.realpath(dir)
      FileUtils.mkdir_p(File.join(dir, "src", "components"))
      src = File.join(dir, "src", "components", "a.rb")
      File.write(src, "")
      compiler = make_compiler(source_dir: File.join(dir, "src"),
                               output_file: File.join(dir, "src", "out.mrb"))
      compiler.instance_variable_set(:@node_command, recording_command(dir))
      compiler.instance_variable_set(:@source_files, [src])
      compiler.instance_variable_set(:@env_file, nil)

      capture_io { compiler.send(:compile_to_mrb) }
      assert_equal File.join(dir, "src"), File.read(File.join(dir, "pwd.txt")).chomp
      argv = File.read(File.join(dir, "argv.txt")).split("\n")
      assert_equal ["-o", "out.mrb", "components/a.rb"], argv[1..]
    end
  end

  # Funicular.env keeps the first value that it reads, and a file of the
  # application can read it as it loads: the environment goes first.
  def test_the_environment_file_goes_to_mrbc_first
    Dir.mktmpdir do |dir|
      dir = File.realpath(dir)
      FileUtils.mkdir_p(File.join(dir, "src", "initializers"))
      src = File.join(dir, "src", "initializers", "app.rb")
      File.write(src, "")
      env = File.join(dir, "src", "out.mrb.env.rb")
      File.write(env, "")
      compiler = make_compiler(source_dir: File.join(dir, "src"),
                               output_file: File.join(dir, "src", "out.mrb"))
      compiler.instance_variable_set(:@node_command, recording_command(dir))
      compiler.instance_variable_set(:@source_files, [src])
      compiler.instance_variable_set(:@env_file, env)

      capture_io { compiler.send(:compile_to_mrb) }
      argv = File.read(File.join(dir, "argv.txt")).split("\n")
      assert_equal ["-o", "out.mrb", "out.mrb.env.rb", "initializers/app.rb"], argv[1..]
    end
  end

  def test_mrbc_runs_in_the_rails_root_when_the_sources_are_below_it
    Dir.mktmpdir do |dir|
      dir = File.realpath(dir)
      FileUtils.mkdir_p(File.join(dir, "app", "funicular"))
      src = File.join(dir, "app", "funicular", "a.rb")
      File.write(src, "")
      Rails.root = Pathname.new(dir)
      compiler = make_compiler(source_dir: File.join(dir, "app", "funicular"),
                               output_file: File.join(dir, "app", "assets", "builds", "app.mrb"))
      compiler.instance_variable_set(:@node_command, recording_command(dir))
      compiler.instance_variable_set(:@source_files, [src])
      compiler.instance_variable_set(:@env_file, nil)

      capture_io { compiler.send(:compile_to_mrb) }
      assert_equal dir, File.read(File.join(dir, "pwd.txt")).chomp
      argv = File.read(File.join(dir, "argv.txt")).split("\n")
      assert_equal ["-o", "app/assets/builds/app.mrb", "app/funicular/a.rb"], argv[1..]
    end
  ensure
    Rails.reset_stub!
  end

  def test_logger_is_used_when_provided
    Dir.mktmpdir do |dir|
      messages = []
      fake_logger = Object.new
      fake_logger.define_singleton_method(:info) { |m| messages << m }
      compiler = prepared_compiler(dir, node: "/bin/true")
      compiler.instance_variable_set(:@logger, fake_logger)

      compiler.send(:compile_to_mrb)
      assert(messages.any? { |m| m.include?("Successfully compiled") })
    end
  end
end
