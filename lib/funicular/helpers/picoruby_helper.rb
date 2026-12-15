# frozen_string_literal: true

require "funicular/session_epoch"

module Funicular
  module Helpers
    # View helpers exposed to ActionView through Funicular::Railtie.
    module PicorubyHelper
      CDN_URL_TEMPLATE = "https://cdn.jsdelivr.net/npm/@picoruby/wasm-wasi@%<version>s/dist/init.iife.js"

      LOCAL_PATHS = {
        local_debug: "/picoruby/debug/init.iife.js",
        local_dist:  "/picoruby/dist/init.iife.js"
      }.freeze

      LOCAL_VARIANTS = {
        local_debug: "debug",
        local_dist:  "dist"
      }.freeze

      LOCAL_DATABASE_METADATA_KEYS = %i[
        funicular_local_database
        funicular_application_id
        funicular_user_key
        funicular_user_key_configured
        funicular_anonymous_only
        funicular_epoch
        funicular_replica_version
      ].freeze

      # Minimal CSS the gem ships for class names it emits itself (e.g.
      # FormBuilder error states). Read once; see assets/funicular.css.
      BASE_CSS_PATH = File.expand_path("../assets/funicular.css", __dir__)

      def self.base_css
        @base_css ||= File.read(BASE_CSS_PATH)
      end

      # Renders a <script> tag that bootstraps PicoRuby.wasm.
      #
      # The source is determined by Funicular.configuration based on the
      # current Rails environment, but can be overridden per call:
      #
      #   <%= picoruby_include_tag %>
      #   <%= picoruby_include_tag source: :cdn %>
      #   <%= picoruby_include_tag source: :local_dist, defer: true %>
      #
      # Also emits Funicular's small base stylesheet (so gem-emitted class names
      # such as form error states render without host-CSS setup); pass
      # base_styles: false to skip it. Any extra options become HTML attributes
      # on the <script> tag.
      #
      # When opted in, the tag also carries the local-database page metadata as
      # data-funicular-* attributes (docs: local_database.md, data
      # isolation): the application id, the user-key contract, and the
      # session epoch. With the feature disabled these attributes are omitted.
      def picoruby_include_tag(source: nil, base_styles: true, **options)
        raise_pending_compile_error
        resolved_source = source ? source.to_sym : Funicular.configuration.source_for(Rails.env)
        src = picoruby_src_for(resolved_source)
        # Caller extras survive, but the framework's contract values
        # always win: a data: override of the epoch or the user key
        # would make the page disagree with its own responses (instant
        # terminal) or boot the wrong namespace. Keys are normalized so
        # a string or dashed spelling cannot smuggle in a duplicate of
        # the same HTML attribute either.
        data = {}
        caller_data = (options.delete(:data) || {}).to_a
        i = 0
        caller_data_size = caller_data.size
        while i < caller_data_size
          key, value = caller_data[i]
          normalized = key.to_s.tr("-", "_").to_sym
          unless LOCAL_DATABASE_METADATA_KEYS.include?(normalized)
            data[normalized] = value
          end
          i += 1
        end
        data.merge!(funicular_page_metadata)
        # The same contract values can arrive as TOP-LEVEL options too
        # ("data-funicular-epoch" => ..., or data_funicular_epoch:).
        # Left in options they reach the tag builder unfiltered and
        # emit a second copy of an attribute the metadata owns -- or,
        # with the feature disabled, the only copy.
        options.keys.each do |key|
          options.delete(key) if reserved_metadata_option?(key)
        end
        script = tag.script("", src: src, data: data, **options)
        return script unless base_styles

        style = tag.style(PicorubyHelper.base_css.html_safe, "data-funicular-base": "")
        safe_join([style, script])
      end

      # In development, a page that loads Funicular does not render while
      # the sources do not compile: the browser would run the app.mrb of
      # the last compile that passed, with no sign of the failure. The
      # error page of Rails shows what mrbc wrote. A page without this tag
      # (plain ERB, an API response) is not concerned.
      def raise_pending_compile_error
        return unless Rails.env.development?
        return unless defined?(Funicular::Middleware)

        error = Funicular::Middleware.last_error
        return unless error

        detail = error.respond_to?(:output) ? error.output.to_s.strip : ""
        detail = error.message if detail.empty?
        raise Funicular::CompileError.new(
          "app.mrb did not compile. Fix the source and reload.\n\n#{detail}", detail
        )
      end

      # Renders the SSR #app container with the server-rendered HTML inside.
      #
      #   <%= funicular_app_container(@ssr[:html]) %>
      #
      # On the client, Funicular hydrates this element instead of rebuilding
      # it. Pass an empty string (the default) to fall back to plain CSR.
      def funicular_app_container(html = "", id: "app", **options)
        content_tag(:div, raw(html.to_s), { id: id }.merge(options))
      end

      # Emits the initial state for client hydration as a global JS variable.
      #
      #   <%= funicular_state_tag(@ssr[:state]) %>
      #   # => <script>window.__FUNICULAR_STATE__ = {...};</script>
      #
      # The JSON is escaped so it cannot break out of the <script> element.
      def funicular_state_tag(state = {})
        json = JSON.generate(state || {})
        # Escape characters that could break out of the <script> element or
        # confuse the HTML parser, using JS unicode escapes that remain valid
        # JSON/JS string content.
        safe = json.gsub("<", "\\u003c").gsub(">", "\\u003e").gsub("&", "\\u0026")
        raw("<script>window.__FUNICULAR_STATE__ = #{safe};</script>")
      end

      # Renders registered Funicular plugin browser assets.
      #
      # Plugins are gems in the Gemfile :funicular group. Their Ruby sources
      # are compiled into app.mrb before the application sources; this helper
      # emits browser assets such as CSS.
      def funicular_plugin_include_tags
        registry = Funicular::Plugin::Registry.new(Rails.root)
        tags = registry.asset_entries.map do |entry|
          logical_path = entry.fetch("logical_path")
          if entry["type"] == "css"
            stylesheet_link_tag(logical_path, "data-turbo-track": "reload")
          else
            tag.script("", type: "application/x-mrb", src: asset_path(logical_path), data: { funicular_plugin: true })
          end
        end
        safe_join(tags)
      rescue Funicular::Plugin::Error => e
        raise e if Rails.env.production?

        tag.comment("Funicular plugin assets skipped: #{e.message}")
      end

      private

      # True for every top-level spelling of a key the page metadata
      # owns: "data-funicular-epoch", :"data-funicular-epoch", and the
      # underscored data_funicular_epoch the tag builder dasherizes.
      # Other data- attributes are the caller's business and survive.
      def reserved_metadata_option?(key)
        normalized = key.to_s.tr("-", "_")
        return false unless normalized.start_with?("data_")

        LOCAL_DATABASE_METADATA_KEYS.include?(
          normalized.delete_prefix("data_").to_sym)
      end

      # The namespace + epoch metadata the client boot reads
      # (DB.read_page_metadata): attribute values are HTML-escaped by
      # the tag helper, so hostile application ids or user keys cannot
      # break out of the attribute. The user-key attribute is OMITTED
      # for signed-out visitors (the client boots the anonymous
      # namespace), and the epoch is stamped through the same session
      # entry the response header uses -- the page and its responses
      # can never disagree at render time.
      def funicular_page_metadata
        config = Funicular.configuration
        return {} unless config.local_database
        config.validate_local_database!
        ctrl = respond_to?(:controller) ? controller : nil
        meta = {
          funicular_local_database: "true",
          funicular_application_id: config.application_id,
        }
        meta[:funicular_anonymous_only] = "true" if config.anonymous_only
        meta[:funicular_replica_version] = config.replica_version if config.replica_version
        # ONE resolver evaluation feeds both the page attribute and the
        # epoch identity below: two evaluations could disagree
        # mid-transition and stamp one user's epoch onto another
        # user's page namespace.
        key = nil
        if config.user_key
          meta[:funicular_user_key_configured] = "true"
          key = Funicular::SessionEpoch.user_key(ctrl)
          meta[:funicular_user_key] = key if key
        end
        # The view's session helper delegates to the controller, where
        # an action named "session" shadows the accessor -- go through
        # request.session, which cannot be shadowed.
        req = respond_to?(:request) ? request : nil
        sess = req && req.session
        if sess && Funicular::SessionEpoch.session_available?(sess)
          meta[:funicular_epoch] = Funicular::SessionEpoch.stamp_identity!(
            sess, Funicular::SessionEpoch.identity_for(key))
        end
        meta
      end

      def picoruby_src_for(source)
        if source == :cdn
          version = Funicular.configuration.cdn_version
          if version.nil? || version.empty?
            raise ArgumentError,
                  "picoruby_include_tag source :cdn requires a version. " \
                  "Set Funicular.configuration.cdn_version or vendor the wasm artifacts via `rake copy_wasm`."
          end
          format(CDN_URL_TEMPLATE, version: version)
        elsif (path = LOCAL_PATHS[source])
          local_picoruby_src(path, source)
        else
          raise ArgumentError,
                "Unknown picoruby source: #{source.inspect}. Expected one of #{Funicular::Configuration::SOURCES.inspect}"
        end
      end

      def local_picoruby_src(path, source)
        cache_key = local_picoruby_cache_key(source)
        return path if cache_key.nil?

        "#{path}?v=#{cache_key}"
      end

      def local_picoruby_cache_key(source)
        variant = LOCAL_VARIANTS.fetch(source)
        version = Funicular.vendored_wasm_version
        wasm = File.join(Funicular::VENDOR_PICORUBY_DIR, variant, "picoruby.wasm")
        mtime = File.mtime(wasm).to_i

        [version || Funicular::VERSION, mtime].join("-")
      rescue Errno::ENOENT
        Funicular.vendored_wasm_version || Funicular::VERSION
      end
    end
  end
end
