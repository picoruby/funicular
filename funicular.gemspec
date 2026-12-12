# frozen_string_literal: true

require_relative "lib/funicular/version"

Gem::Specification.new do |spec|
  spec.name = "funicular"
  spec.version = Funicular::VERSION
  spec.authors = ["HASUMI Hitoshi"]
  spec.email = ["hasumikin@gmail.com"]

  spec.summary = "Rails plugin for client-side Ruby development with PicoRuby"
  spec.description = "Funicular enables you to write client-side UI components in Ruby, powered by PicoRuby.wasm"
  spec.homepage = "https://github.com/picoruby/funicular"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.2.0"

  # spec.metadata["allowed_push_host"] = "TODO: Set to your gem server 'https://example.com'"

  spec.metadata["homepage_uri"] = "https://picoruby.org/funicular"
  spec.metadata["source_code_uri"] = spec.homepage
  spec.metadata["changelog_uri"] = "https://github.com/picoruby/funicular/blob/master/CHANGELOG.md"

  # Specify which files should be added to the gem when it is released.
  # The `git ls-files -z` loads the files in the RubyGem that have been added into git.
  gemspec = File.basename(__FILE__)
  spec.files = IO.popen(%w[git ls-files -z], chdir: __dir__, err: IO::NULL) do |ls|
    ls.readlines("\x0", chomp: true).reject do |f|
      (f == gemspec) ||
        f.start_with?(*%w[bin/ test/ spec/ features/ .git .github appveyor Gemfile])
    end
  end

  # `rake copy_wasm` (which `rake build` depends on) writes the vendored
  # PicoRuby.wasm and mrbc artifacts. Git tracks them. Add the files on
  # disk to the gem file list also, so that a build ships the artifacts
  # that `rake copy_wasm` wrote a moment ago.
  vendor_root = File.join(__dir__, "lib", "funicular", "vendor")
  if Dir.exist?(vendor_root)
    vendored = Dir.glob(File.join(vendor_root, "**", "*")).reject { |f| File.directory?(f) }
    vendored.map! { |f| f.sub("#{__dir__}/", "") }
    spec.files = (spec.files + vendored).uniq.sort
  end
  spec.bindir = "exe"
  spec.executables = spec.files.grep(%r{\Aexe/}) { |f| File.basename(f) }
  spec.require_paths = ["lib"]

  # Dependencies
  spec.add_dependency "rails", "~> 8.0"
  # The compiler reads the application sources to order them. Ruby 3.3
  # and later have prism as a default gem.
  spec.add_dependency "prism"

  # Post-install message
  spec.post_install_message = <<~MSG

    Thank you for installing Funicular!

    Funicular bundles a WebAssembly build of mrbc, which compiles your
    Ruby code to .mrb bytecode. Make sure Node.js is installed on machines
    that run the compilation.

    Funicular works in two modes:

      Standalone: include PicoRuby.wasm directly in any HTML page using the
      bundled WASM artifacts. No server framework required.

      Rails integration: use the Railtie, middleware, and view helpers for
      seamless asset pipeline support.
        bin/rails funicular:install

    For Web App Developers: https://picoruby.org/funicular
    For Funicular Contributors: https://github.com/picoruby/funicular

  MSG

  # For more information and examples about making a new gem, check out our
  # guide at: https://bundler.io/guides/creating_gem.html
end
