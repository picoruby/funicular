module Funicular
  # Raised by Component#patch when a component does not settle: every
  # update of it runs patch again (an unconditional patch in
  # component_updated, for example).
  class UpdateLoopError < StandardError; end

  class Component
    class StateAccessor
      def initialize(state_hash)
        @state = state_hash
      end

      def [](key)
        @state[key]
      end

      def fetch(key, default = nil)
        return @state.fetch(key) if default.nil? && @state.key?(key)
        @state.fetch(key, default)
      end

      def key?(key)
        @state.key?(key)
      end

      def to_h
        @state
      end
    end

    class ResourceAccessor
      def initialize(data, states, errors)
        @data = data
        @states = states
        @errors = errors
      end

      def [](key)
        @data[key]
      end

      def fetch(key, default = nil)
        return @data.fetch(key) if default.nil? && @data.key?(key)
        @data.fetch(key, default)
      end

      def loading?(key)
        @states[key] == :pending || @states[key] == :loading
      end

      def error?(key)
        @states[key] == :rejected
      end

      def error(key)
        @errors[key]
      end
    end

    include Tags

    attr_accessor :props, :vdom, :dom_element, :mounted, :runtime, :children, :current_children
    attr_reader :refs

    # The nearest ErrorBoundary around this component, nil when there is
    # none. The renderer sets it when it makes the instance.
    attr_accessor :error_boundary

    # Opt out of DSL collision detection for the given method names. The
    # shadowed tag remains reachable through tag(:name, ...).
    def self.allow_dsl_override(*names)
      @dsl_overrides ||= [] #: Array[Symbol]
      @dsl_overrides.concat(names)
    end

    def self.dsl_overrides
      @dsl_overrides ||= [] #: Array[Symbol]
    end

    # Layer 1: catches `def`, `define_method`, and `alias` in subclasses at
    # class-definition time, and attr_* too: mruby fires this hook for it
    # since mruby/mruby#8223, as CRuby does. Included modules never fire it;
    # validate_dsl_conflicts! covers those.
    def self.method_added(name)
      if self != Funicular::Component && Funicular::Tags::RESERVED_DSL[name] && !dsl_overrides.include?(name)
        kind = Funicular::Tags::RESERVED_DSL[name] == :tag ? "<#{name}> tag helper" : "##{name} helper"
        raise Funicular::DSLCollisionError,
          "#{self}##{name} collides with the Funicular DSL (#{kind}). " \
          "Rename it (e.g. `#{name}_value`), or declare `allow_dsl_override :#{name}` " \
          "and use `tag(:#{name}, ...)` to emit the element."
      end
      super
    end

    # Layer 2: once per class, sweep methods the method_added hook cannot
    # see (user-included modules, attr_* on an older mruby).
    def self.validate_dsl_conflicts!
      return if @dsl_validated
      if instance_method(:render).arity != 0
        raise Funicular::DSLCollisionError,
          "#{self}#render must not take parameters as of Funicular 0.4.0: " \
          "delete the parameter (`def render`) and drop the `h.` receivers " \
          "inside; tags are bareword methods on the component now."
      end
      ancestors.each do |mod|
        break if mod == Funicular::Component || mod == Funicular::Tags
        next unless mod.is_a?(Module)
        methods = mod.instance_methods(false) + mod.private_instance_methods(false)
        offenders = methods.select { |m| Funicular::Tags::RESERVED_DSL[m] } - dsl_overrides #: Array[Symbol]
        next if offenders.empty?
        raise Funicular::DSLCollisionError,
          "#{mod} defines methods that collide with the Funicular DSL: " \
          "#{offenders.map { |m| m.to_s }.join(', ')}. Rename them, or declare " \
          "`allow_dsl_override` and use `tag(...)` to emit the element."
      end
      @dsl_validated = true
    end

    def initialize(props = {})
      @props = props
      @state = initialize_state || {}
      @state_accessor = nil
      @resource_accessor = nil
      @style_accessor = nil
      @runtime = Funicular::Runtime.new
      @children = [] #: Array[Funicular::VDOM::child_t]
      @vdom = nil
      @dom_element = nil
      @refs = {} #: Hash[Symbol, JS::Element]
      @event_listeners = [] #: Array[Integer]
      @mounted = false
      @error_boundary = nil
      @discarded = false
      @hydrated_by_parent = false
      @updating = false
      @pending_patch = nil
      @update_hook_tasks = [] #: Array[Task]
      @child_components = [] #: Array[Funicular::Component]

      # Initialize suspense state
      @suspense_data = {} #: Hash[Symbol, untyped]
      @suspense_states = {} #: Hash[Symbol, Symbol]
      @suspense_errors = {} #: Hash[Symbol, untyped]
      @suspense_pending_timers = [] #: Array[Integer]
      self.class.suspense_definitions.each_key do |name|
        @suspense_states[name] = :pending
      end

      # Register component for debugging in development mode
      @__debug_id__ = Funicular::Debug.register_component(self) if Funicular::Debug.enabled?
    end

    def state
      @state_accessor ||= StateAccessor.new(@state)
    end

    def resources
      @resource_accessor ||= ResourceAccessor.new(@suspense_data, @suspense_states, @suspense_errors)
    end

    def styles
      @style_accessor ||= self.class.style_accessor_class.new(self.class.styles_definitions)
    end

    # Override this method in subclasses to define initial state
    def initialize_state
      {}
    end

    # Merge externally provided state into the component before rendering.
    # Used by SSR to inject server data, and by client hydration to restore
    # the same state from window.__FUNICULAR_STATE__ so the first client
    # render matches the server HTML. Top-level keys are symbolized so they
    # are reachable via state[:foo] (StateAccessor uses symbol keys); nested
    # values are left untouched (components read them with string keys).
    def seed_state(state_hash)
      return self if state_hash.nil?
      return self if state_hash.respond_to?(:empty?) && state_hash.empty?

      symbolized = {} #: Hash[Symbol, untyped]
      state_hash.each do |key, value|
        symbolized[key.to_sym] = value
      end
      @state = @state.merge(symbolized)
      @state_accessor = nil
      self
    end

    # Bind a state key to a local-database Relation (docs decision 10):
    # the block runs once now, and again after every change event on the
    # relation's table. Each evaluation re-subscribes (a branchy block
    # may return a different model's relation this time) and patches
    # state[key], triggering a re-render. Subscriptions die with the
    # component (see unmount), even when a lifecycle hook raises.
    def watch(key, &block)
      unless block
        raise ArgumentError, "watch requires a block returning a Relation"
      end
      evaluate_watch(key, block)
      nil
    end

    # Framework use (the subscription re-enters here on every event).
    def evaluate_watch(key, block)
      relation = block.call
      unless relation.is_a?(Funicular::Relation)
        raise ArgumentError,
          "the watch(:#{key}) block must return a Funicular::Relation, " \
          "got #{relation.class}; for hashes, counts, or raw SQL, " \
          "subscribe with Model.on_change and patch state yourself"
      end
      # Materialize BEFORE touching subscriptions: if the query raises,
      # neither a fresh subscription leaks (initial watch) nor the
      # previous healthy one is lost (re-evaluation). Next-tick delivery
      # guarantees no change event interleaves with this evaluation.
      records = relation.to_a
      source = relation.__event_source
      watches = (@__watches ||= {}) # steep:ignore UnannotatedEmptyCollection
      old = watches[key]
      Funicular::DB.unsubscribe(old) if old
      component = self
      watches[key] = Funicular::DB.subscribe(source[0], source[1]) do |r, t|
        component.evaluate_watch(key, block)
      end
      if @mounted
        # The normal update contract: patch runs the update lifecycle
        # (component_will_update/component_updated/component_raised),
        # normalizes values, and re-renders. The bus's next-tick
        # delivery guarantees we are never inside another update here.
        patch(key => records)
      else
        # Before mount there is no update lifecycle to honor yet: land
        # the initial data directly so state is ready for the first
        # render.
        @state = @state.merge({ key => records })
        @state_accessor = nil
      end
      nil
    end

    def cleanup_watches
      watches = @__watches
      return nil unless watches
      keys = watches.keys
      keys_size = keys.size
      i = 0
      while i < keys_size
        Funicular::DB.unsubscribe(watches[keys[i]])
        i += 1
      end
      @__watches = {}
      nil
    end

    # Load all registered suspense data
    # Called automatically in component_mounted if suspense definitions exist
    def load_suspense_data
      self.class.suspense_definitions.each do |name, loader|
        load_single_suspense(name, loader)
      end
    end

    # Load a single suspense data by name
    def load_single_suspense(name, definition = nil)
      definition ||= self.class.suspense_definitions[name]
      return unless definition
      return if @suspense_states[name] == :loading

      # Support both old format (just loader) and new format (hash with loader and on_resolve)
      if definition.is_a?(Hash)
        loader = definition[:loader]
        on_resolve = definition[:on_resolve]
        min_delay = definition[:min_delay]
      else
        loader = definition
        on_resolve = nil
        min_delay = nil
      end

      @suspense_states[name] = :loading
      start_time = Time.now.to_f * 1000  # Convert to milliseconds

      # Helper to finalize resolve
      do_resolve = ->(data) {
        @suspense_data[name] = data
        @suspense_states[name] = :resolved
        @suspense_errors[name] = nil
        if on_resolve
          # on_resolve callback is expected to call patch() which triggers re-render
          instance_exec(data, &on_resolve)
        else
          re_render if @mounted
        end
      }

      resolve = ->(data) {
        if min_delay
          elapsed = (Time.now.to_f * 1000) - start_time
          remaining = min_delay - elapsed
          if remaining > 0
            # Delay resolve to ensure minimum loading time
            timer_id = JS.global.setTimeout(remaining.to_i) do
              do_resolve.call(data) if @mounted
            end
            @suspense_pending_timers << timer_id
          else
            do_resolve.call(data)
          end
        else
          do_resolve.call(data)
        end
      }

      reject = ->(error) {
        @suspense_data[name] = nil
        @suspense_states[name] = :rejected
        @suspense_errors[name] = error
        re_render if @mounted
      }

      # Execute loader with resolve/reject callbacks
      instance_exec(resolve, reject, &loader)
    end

    # Reload suspense data (useful for retry or refresh)
    def reload_suspense(name)
      @suspense_states[name] = :pending
      load_single_suspense(name)
    end

    # Check if suspense data is loading
    def suspense_loading?(*names)
      names = self.class.suspense_definitions.keys if names.empty?
      names.any? { |name| @suspense_states[name] == :pending || @suspense_states[name] == :loading }
    end

    # Check if suspense data has error
    def suspense_error?(name)
      @suspense_states[name] == :rejected
    end

    # Get suspense error
    def suspense_error(name)
      @suspense_errors[name]
    end

    # Suspense helper for render method
    #
    # @param fallback [Proc] Content to show while loading
    # @param error [Proc] Optional content to show on error (receives error as argument)
    # @yield Block to render when data is loaded
    #
    # @example
    #   suspense(fallback: -> { div { "Loading..." } }) do
    #     div { user.name }
    #   end
    #
    # @example with error handling
    #   suspense(
    #     fallback: -> { div { "Loading..." } },
    #     error: ->(e) { div { "Error: #{e}" } }
    #   ) do
    #     div { user.name }
    #   end
    def render_suspense(name, fallback:, error: nil, &block)
      current_children = @current_children
      child_count_before = current_children&.size
      result = nil

      if @suspense_states[name] == :rejected
        result = if error
          error.call(@suspense_errors[name])
        else
          fallback.call
        end
      elsif suspense_loading?(name)
        result = fallback.call
      else
        result = block.call(resources)
      end

      if current_children && current_children.size == child_count_before
        add_child_from_view(result)
      end

      result
    end

    # Class methods for styles DSL. The block is instance_exec'd on a
    # StyleBuilder cleanroom so barewords define styles; it also receives
    # the builder for the explicit `styles { |css| css.define(...) }` form.
    def self.styles(&block)
      builder = StyleBuilder.new
      builder.instance_exec(builder, &block) # steep:ignore
      @styles_definitions = builder.to_definitions
      @style_accessor_class = nil
    end

    def self.styles_definitions
      @styles_definitions ||= {}
    end

    # Per-class accessor with one real method per declared style name.
    def self.style_accessor_class
      @style_accessor_class ||= StyleAccessor.accessor_for(styles_definitions)
    end

    # Suspense DSL - register async data loaders
    #
    # @param name [Symbol] Name of the suspense data (becomes accessible as method)
    # @param loader [Proc] Lambda that receives resolve and reject callbacks
    # @param on_resolve [Proc] Optional callback called with data after resolve, before re-render
    # @param min_delay [Integer] Minimum time in ms to show loading state (prevents flickering)
    #
    # @example
    #   use_suspense :user, ->(resolve, reject) {
    #     User.find(props[:id]) do |user, error|
    #       error ? reject.call(error) : resolve.call(user)
    #     end
    #   }
    #
    # @example with on_resolve callback and min_delay
    #   use_suspense :current_user,
    #     ->(resolve, reject) { Session.current_user { |u, e| ... } },
    #     on_resolve: ->(user) { patch(user: { username: user.username }) },
    #     min_delay: 300  # Show loading spinner for at least 300ms
    def self.use_suspense(name, loader, on_resolve: nil, min_delay: nil)
      @suspense_definitions ||= {} # steep:ignore UnannotatedEmptyCollection
      @suspense_definitions[name] = { loader: loader, on_resolve: on_resolve, min_delay: min_delay }
    end

    def self.suspense_definitions
      @suspense_definitions ||= {}
    end

    # True while patch is re-rendering this component: from
    # component_will_update to the end of the DOM update. The hooks that
    # follow (component_mounted of new children, component_updated) run
    # after it, when this is false again.
    def updating?
      @updating
    end

    # The renders one patch may run in a row: its own, and one for each
    # round of patches that arrived during the render before.
    MAX_UPDATE_ROUNDS = 50

    # Update state and trigger re-render.
    #
    # One round is: component_will_update, the render, then the hooks
    # (component_mounted of new children, component_updated).
    #
    # A patch that a hook of the round calls, in the same task, does not
    # render inside the round. Its state is merged at once, so code that
    # reads state sees it, and patch renders it in the next round. The
    # same holds for a patch that arrives during the render itself. A
    # component whose hook patches in every round never settles: that
    # raises UpdateLoopError after MAX_UPDATE_ROUNDS renders.
    #
    # A hook may suspend its task (a child that fetches in
    # component_mounted). A patch from another task meanwhile, an input
    # event for example, is a patch of its own: it renders at once.
    def patch(new_state)
      return unless @mounted

      # Convert JS::Object values to Ruby native types automatically
      normalized_state = {} #: Hash[Symbol, untyped]
      new_state.each do |key, value|
        normalized_state[key] = normalize_state_value(value)
      end

      task = Task.current
      if @updating || update_hooks_running_in?(task)
        @state = @state.merge(normalized_state)
        @state_accessor = nil  # Invalidate accessor to reflect new state
        pending = @pending_patch
        @pending_patch = pending ? pending.merge(normalized_state) : normalized_state
        return
      end

      rounds = 0
      rendering = false
      begin
        while true
          @updating = true
          rendering = true
          component_will_update if respond_to?(:component_will_update)

          # What arrived since the last render: the patches of the round
          # before, and a patch during component_will_update. They are
          # newer than this round's own state, so they go on top.
          late = @pending_patch
          @pending_patch = nil
          normalized_state = normalized_state.merge(late) if late

          @state = @state.merge(normalized_state)
          @state_accessor = nil  # Invalidate accessor to reflect new state
          render_update
          @updating = false
          rendering = false

          run_update_hooks(task)

          pending = @pending_patch
          break unless pending
          # Unmounted in a hook: nothing is left to render.
          unless @mounted
            @pending_patch = nil
            break
          end
          # Another task is in its render: that render takes the pending
          # state with it.
          break if @updating
          rounds += 1
          if MAX_UPDATE_ROUNDS <= rounds
            raise UpdateLoopError,
              "#{self.class} did not settle after #{MAX_UPDATE_ROUNDS} renders in a row: " \
              "patch(#{pending.keys.join(', ')}) runs in every update. " \
              "Give the patch in the hook a condition, so that it stops when the state is right."
          end
          normalized_state = {} #: Hash[Symbol, untyped]
        end
      rescue => e
        @pending_patch = nil
        Funicular.report_component_error(self.class, "update", e)
        component_raised(e) if respond_to?(:component_raised)
        @updating = false if rendering
        rendering = false
        # A boundary around this component shows its fallback, and the
        # caller of patch (an event handler, a callback) goes on.
        raise e unless hand_to_error_boundary(e)
      ensure
        @updating = false if rendering
      end
    end

    # The boundary that components made in this component's render get:
    # the one around this component. An ErrorBoundary gives itself.
    def error_boundary_for_children
      @error_boundary
    end

    # True when this component left the tree before it was mounted (a
    # boundary put its fallback in the place of the subtree). The hooks
    # of such a component do not run.
    def discarded?
      @discarded
    end

    # The patcher calls this for a component that leaves the tree. A
    # mounted one unmounts. One that never got its component_mounted is
    # marked, so that the hook loop of an ancestor does not mount it
    # afterward. The components below it leave with it: only the root of
    # a mount knows them all (@child_components), and this one may be a
    # component in the middle of the tree.
    def leave_tree
      below = [] #: Array[Funicular::Component]
      collect_child_components_recursive(@vdom, below) if @vdom
      if @mounted
        unmount
      else
        @discarded = true
        cleanup_events
        cleanup_watches
      end
      i = 0
      while i < below.length
        below[i].leave_tree
        i += 1
      end
    end

    # Give an exception of this component (its render in a patch, one of
    # its hooks) to the boundary around it. True when the boundary took
    # it: the fallback is in the place of the subtree. False when there
    # is no boundary, or when the boundary failed too: the caller raises.
    def hand_to_error_boundary(error)
      boundary = Funicular.error_boundary_of(error) || @error_boundary
      return false unless boundary
      boundary.show_error(error, { component_class: self.class.to_s, props: @props })
    rescue => boundary_error
      Funicular.report_error("the ErrorBoundary around #{self.class}", boundary_error)
      false
    end

    # component_mounted of this component, called by the component that
    # mounted it. An exception goes to the boundary around this component.
    def run_component_mounted
      return unless respond_to?(:component_mounted)
      begin
        component_mounted
      rescue => e
        Funicular.report_component_error(self.class, "mount", e)
        raise e unless hand_to_error_boundary(e)
      end
    end

    # component_updated of this component, with the same rule.
    def run_component_updated
      call_component_updated
    rescue => e
      Funicular.report_component_error(self.class, "update", e)
      raise e unless hand_to_error_boundary(e)
    end

    # Mount component to a DOM container
    def mount(container)
      return if @mounted

      begin
        component_will_mount if respond_to?(:component_will_mount)

        @container = container
        new_vdom = build_vdom
        @dom_element = VDOM::Renderer.new(nil, @runtime, error_boundary_for_children).render(new_vdom)
        bind_events(@dom_element, new_vdom)
        collect_refs(@dom_element, new_vdom)
        collect_child_components(new_vdom)
        container.appendChild(@dom_element)
        @vdom = new_vdom
        @mounted = true

        # Start loading suspense data after mounted
        load_suspense_data if self.class.suspense_definitions.any?

        # Mark child components as mounted and call their lifecycle hooks
        @child_components.each do |child|
          # A boundary took this child out with its fallback.
          next if child.discarded?
          child.mounted = true
          child.run_component_mounted
        end

        component_mounted if respond_to?(:component_mounted)
      rescue => e
        # A failed mount never reaches unmount (@mounted is still
        # false), so watch subscriptions taken before/during the mount
        # must be released here or they would pin the dead component.
        cleanup_watches
        Funicular.report_component_error(self.class, "mount", e)
        component_raised(e) if respond_to?(:component_raised)
        raise e
      end
    end

    # Hydrate this component against server-rendered DOM.
    #
    # Unlike mount, which builds a fresh DOM tree via VDOM::Renderer, hydrate
    # reuses the existing DOM produced by the server: it builds the VDOM,
    # associates it with the existing nodes, and only attaches event listeners
    # and refs (plus wiring child components). The first client render must
    # match the server HTML, which is why state is seeded from
    # window.__FUNICULAR_STATE__ before calling this.
    # Hydrate as a component that its parent hydrates
    # (hydrate_child_components). Such a component gets no container, as
    # a child that a mount renders gets none: the patch of its parent
    # takes its DOM node out, not its own unmount.
    def hydrate_as_child(dom_element)
      @hydrated_by_parent = true
      hydrate(dom_element)
    end

    def hydrate(dom_element)
      return if @mounted

      begin
        # Inside the begin so a nil element takes the same cleanup path
        # (releasing watch subscriptions) as every other hydrate failure.
        raise "hydrate: missing server DOM element" unless dom_element

        component_will_mount if respond_to?(:component_will_mount)

        # The router/start sets the container; without it, unmount could not
        # detach this subtree later. Derive it from the existing DOM.
        @container ||= dom_element.parentNode unless @hydrated_by_parent
        @dom_element = dom_element

        new_vdom = build_vdom

        if hydration_match?(new_vdom, dom_element)
          # Wire child components first so their instances exist for collection.
          hydrate_child_components(new_vdom, dom_element)

          # Reuse the same positional walks as mount: they skip Component vnodes
          # (children manage their own events/refs during their own hydrate).
          bind_events(dom_element, new_vdom)
          collect_refs(dom_element, new_vdom)
          collect_child_components(new_vdom)
        else
          # Server and client disagree on structure (nondeterministic render or
          # stale state). Recover by discarding the server DOM and rendering a
          # fresh tree, the same way mount does. The page stays usable; only the
          # first-paint reuse is lost for this subtree.
          warn_hydration_mismatch(new_vdom, dom_element)
          @dom_element = full_render_fallback(new_vdom, dom_element)
        end

        @vdom = new_vdom
        @mounted = true

        load_suspense_data if self.class.suspense_definitions.any?

        @child_components.each do |child|
          next if child.discarded?
          unless child.mounted
            child.mounted = true
            child.run_component_mounted
          end
        end

        component_mounted if respond_to?(:component_mounted)
      rescue => e
        # Same as mount: a failed hydrate cannot be unmounted, so the
        # watch subscriptions must not outlive it.
        cleanup_watches
        Funicular.report_component_error(self.class, "hydrate", e)
        component_raised(e) if respond_to?(:component_raised)
        raise e
      end
    end

    # Navigation guard: return a String message to ask the user for
    # confirmation before this component is navigated away from (router
    # navigation, browser back/forward, reload, tab close), or nil to
    # allow leaving freely. Consulted by the router and its beforeunload
    # listener; override in components with unsaved work:
    #
    #   def navigation_guard
    #     state[:dirty] ? "Unsaved changes will be lost. Leave?" : nil
    #   end
    #
    # Must not suspend (no fetch/HTTP): the beforeunload path runs it on
    # the synchronous JS event dispatch stack.
    def navigation_guard
      nil
    end

    # Unmount component from DOM
    def unmount
      return unless @mounted
      # puts "==> Unmounting: #{self.class} id: #{@__debug_id__}"

      begin
        component_will_unmount if respond_to?(:component_will_unmount)

        # Unmount child components first
        # puts "  > Unmounting children: #{@child_components.map(&:class).join(', ')}"
        @child_components.each do |child|
          child.unmount if child.respond_to?(:unmount)
        end
        @child_components = [] #: Array[Funicular::Component]

        cleanup_events
        cleanup_suspense_timers
        @container.removeChild(@dom_element) if @container && @dom_element
        @mounted = false
        @dom_element = nil
        @vdom = nil
        @refs = {}

        # Unregister component from debugging in development mode
        Funicular::Debug.unregister_component(@__debug_id__) if @__debug_id__

        component_unmounted if respond_to?(:component_unmounted)
      rescue => e
        component_raised(e) if respond_to?(:component_raised)
        raise e
      ensure
        # Watch subscriptions die with the component NO MATTER WHAT: a
        # raising lifecycle hook must not leave a zombie watcher
        # patching an unmounted component (docs decision 10).
        cleanup_watches
      end
    end

    # Override this method in subclasses to define render logic
    def render
      raise "Subclasses must implement render"
    end

    # Build VDOM tree from render method
    # Called by VDOM::Renderer, Differ, and Patcher
    def build_vdom
      self.class.validate_dsl_conflicts!
      previous_rendering = @rendering
      previous_children = @current_children
      @rendering = true
      @current_children = nil
      # What component_updated gets as the previous props and state: the
      # ones of the render before this one. A new Hash replaces props and
      # state at every change, so the references are enough.
      @previous_props = @rendered_props
      @previous_state = @rendered_state
      @rendered_props = @props
      @rendered_state = @state
      begin
        result = render
      ensure
        @rendering = previous_rendering
        @current_children = previous_children
      end

      # Convert render result to VNode
      vnode = normalize_vnode(result)

      # Add data-component attribute to the root element
      if Funicular.env.development? && vnode
        add_data_component_attribute(vnode)
      end

      vnode
    end

    # Calls the component_updated of the application, when it has one.
    # Called by patch and by the Patcher (a kept child that rendered).
    # The hook may take the props and the state of the render before:
    #
    #   def component_updated(prev_props, prev_state)
    #     load_rows unless prev_props[:tab] == props[:tab]
    #   end
    #
    # A hook with no parameter is called with none. prev_state is the
    # Hash of the state (prev_state[:name]).
    def call_component_updated
      return unless respond_to?(:component_updated)
      hook = method(:component_updated)
      arity = hook.arity
      if arity == 0
        hook.call
      elsif arity == 1
        hook.call(@previous_props || @props)
      else
        hook.call(@previous_props || @props, @previous_state || @state)
      end
    end

    # Bind event handlers to DOM elements
    # Called by VDOM::Renderer and Patcher
    def bind_events(dom_element, vnode)
      # Skip Component vnodes - they manage their own events
      return if vnode.is_a?(VDOM::Component)
      return unless vnode.is_a?(VDOM::Element)

      event_types = [] #: Array[String]

      vnode.props.each do |key, value|
        key_str = key.to_s
        next unless VDOM.event_attribute?(key_str)

        event_name = key_str[2..-1]&.downcase || ""
        event_types << event_name
        stops = stops_propagation?(vnode.props[:stop_propagation], event_name)

        # Every handler block starts with `next unless @mounted`. A
        # handler runs as a task after the event dispatch, and an event
        # can wait in its queue while another handler unmounts this
        # component (a link in a row with an onclick): that event is
        # dropped, because its handler would read the state of a
        # component that is gone.

        # addEventListener expects a block, not a Proc
        callback_id = case value
        when Symbol
          result = dom_element.addEventListener(event_name, stop_propagation: stops) do |event|
            next unless @mounted
            begin
              self.send(value, event)
            rescue => e
              report_handler_error(event_name, "##{value}", e)
              component_raised(e) if respond_to?(:component_raised)
            end
          end
          result
        when Method
          result = dom_element.addEventListener(event_name, stop_propagation: stops) do |event|
            next unless @mounted
            begin
              # @type var value: Method
              # Check if Method expects arguments (arity)
              if value.arity == 0
                value.call
              else
                value.call(event)
              end
            rescue => e
              report_handler_error(event_name, "##{value.name}", e)
              component_raised(e) if respond_to?(:component_raised)
            end
          end
          result
        when Proc
          result = dom_element.addEventListener(event_name, stop_propagation: stops) do |event|
            next unless @mounted
            begin
              # @type var value: Proc
              # Check if Proc expects arguments (arity)
              if value.arity == 0
                value.call
              else
                value.call(event)
              end
            rescue => e
              report_handler_error(event_name, "(proc)", e)
              component_raised(e) if respond_to?(:component_raised)
            end
          end
          result
        else
          raise "Invalid event handler: #{value.class}. Must be Symbol, Method, or Proc."
        end

        @event_listeners << callback_id
      end

      # Debug attribute for DevTools: the event types bound on this element.
      # An element that has no handler left loses the attribute, so it
      # always tells the handlers of the last render. The is_a? test
      # narrows the type for steep.
      if Funicular::Debug.enabled? && dom_element.is_a?(JS::Element)
        if event_types.length > 0
          dom_element.setAttribute("data-event-listeners", event_types.join(","))
        else
          dom_element.removeAttribute("data-event-listeners")
        end
      end

      # Recursively bind events for children
      if vnode.children
        children = VDOM.child_nodes(dom_element)
        vnode.children.each_with_index do |child_vnode, index|
          if child_vnode.is_a?(VDOM::Element)
            child_element = children[index]
            bind_events(child_element, child_vnode) if child_element
          elsif child_vnode.is_a?(VDOM::Component)
            # Component vnodes handle their own events in render_component
            # Skip them here to avoid duplicate event binding
          end
        end
      end
    end

    # Report an exception of an event handler with its component and its
    # handler. The handler does not raise it again: the JS bridge only
    # writes it once more ("Callback <id>: ..."), with no component. The
    # page stays, and the next event runs. Never raises itself.
    def report_handler_error(event_name, handler, error)
      Funicular.report_error("#{self.class}#{handler} (on#{event_name})", error)
    end

    # Collect ref elements from VDOM
    # Called by VDOM::Renderer and Patcher
    def collect_refs(dom_element, vnode, refs_map = {})
      # Skip Component vnodes - they manage their own refs
      return refs_map if vnode.is_a?(VDOM::Component)
      return refs_map unless vnode.is_a?(VDOM::Element)

      if vnode.props[:ref]
        ref_name = vnode.props[:ref].to_sym
        @refs[ref_name] = dom_element
        refs_map[ref_name] = dom_element
      end

      if vnode.children
        children = VDOM.child_nodes(dom_element)
        vnode.children.each_with_index do |child_vnode, index|
          if child_vnode.is_a?(VDOM::Element)
            child_element = children[index]
            collect_refs(child_element, child_vnode, refs_map) if child_element
          elsif child_vnode.is_a?(VDOM::Component)
            # Component vnodes handle their own refs in render_component
            # Skip them here to avoid duplicate processing
          end
        end
      end

      refs_map
    end

    # Cleanup event listeners
    # Called by VDOM::Patcher
    def cleanup_events
      @event_listeners.each do |callback_id|
        JS::Object.removeEventListener(callback_id)
      end
      @event_listeners = [] #: Array[Integer]

      # NOTE: Do NOT cleanup child component events here!
      # Child components manage their own events and will cleanup
      # when they themselves re-render or unmount
    end

    # Cleanup pending suspense timers
    def cleanup_suspense_timers
      return unless @suspense_pending_timers
      @suspense_pending_timers.each do |timer_id|
        JS.global.clearTimeout(timer_id)
      end
      @suspense_pending_timers = [] #: Array[Integer]
    end

    private

    public

    def normalize_vnode_for_view(value)
      normalize_vnode(value)
    end

    # Internal element factory shared by the Tags mixin, FormBuilder, and
    # the framework helpers. One instance per component; ViewContext itself
    # is stateless (the render cursor lives on the component).
    def __view__
      @__view__ ||= ViewContext.new(self)
    end

    def routes
      @runtime.routes
    end

    # Bareword DSL helpers available inside render (self is the component).
    def component(component_class, props = {}, &block)
      __view__.component(component_class, props, &block)
    end

    # An <svg> element. The block takes a builder; every method of the
    # builder makes an SVG element (see Funicular::SvgBuilder).
    def svg(props = {}, &block)
      __view__.svg_tag(:svg, props, &block)
    end

    # Any SVG element, for a component that has one as its root:
    #
    #   def render
    #     svg_tag(:g) { |s| s.rect(height: props[:value]) }
    #   end
    def svg_tag(name, props = {}, &block)
      __view__.svg_tag(name, props, &block)
    end

    # A text node beside the elements of a block (see ViewContext#text_node).
    def text_node(value)
      __view__.text_node(value)
    end

    def outlet
      router = @runtime&.router
      depth = router&.current_layouts&.index(self.class)
      return unless router && depth

      # __route__ is the path with its query: a change of the query alone
      # must reach the page through every layout.
      nested = router.current_layouts[depth + 1]
      return component(nested, preserve: true, __route__: router.current_location) if nested

      route = router.current_route
      return unless route

      # The page raised: the error page is in its place (see
      # Router#mount_layouts_with_error_page).
      if router.page_error
        return component(router.error_page_class,
                         router.error_page_props.merge(key: "page-error:#{router.current_path}"))
      end

      # The path decides which page is mounted: the key makes a new page
      # when the path changes (/drawings/1 -> /drawings/2), and preserve
      # keeps the page when only the query changes (?open=1 -> ?open=2).
      # The kept page renders with the new props.
      component(route[0], route[1].merge(preserve: true, key: "page:#{router.current_path}"))
    end

    def form_for(model_key, options = {}, &block)
      build_form_for(__view__, model_key, options, &block)
    end

    def link_to(path, **options, &block)
      build_link_to(__view__, path, **options, &block)
    end

    def button_to(path, method: :post, **options, &block)
      build_button_to(__view__, path, method: method, **options, &block)
    end

    def suspense(name, fallback:, error: nil, &block)
      render_suspense(name, fallback: fallback, error: error, &block)
    end

    def add_child_from_view(child)
      unless @rendering
        raise Funicular::RenderContextError,
          "view DSL called outside render (tags may only be used while the component is rendering)"
      end
      current_children = @current_children
      return unless current_children

      normalized = normalize_vnode(child)
      current_children << normalized if normalized
    end

    def build_form_for(h, model_key, options = {}, &block)
      on_submit = options.delete(:on_submit)
      form_class = options.delete(:class)

      submit_handler = if on_submit
        ->(event) do
          event.preventDefault
          form_data = collect_form_data(event, model_key)

          case on_submit
          when Symbol
            send(on_submit, form_data)
          when Method
            on_submit.call(form_data)
          when Proc
            on_submit.call(form_data)
          else
            raise "on_submit must be Symbol, Method, or Proc, got #{on_submit.class}"
          end
        end
      else
        ->(event) { event.preventDefault }
      end

      h.form({ onsubmit: submit_handler, class: form_class }.merge(options)) do
        builder = Funicular::FormBuilder.new(self, h, model_key, options)
        block.call(builder)
      end
    end

    # A link stops its click (stop_propagation: true unless the caller
    # passes false). The handlers run as tasks in no fixed order: with an
    # onclick on an ancestor (a table row), the handler of the row could
    # navigate first, and the click on the link would go to the page of
    # the row. An onclick: of the caller runs before the navigation.
    #
    # No preventDefault here: the handler runs after the dispatch, where
    # it has no effect. The picoruby-wasm listener calls it in the
    # dispatch for a click on an <a>.
    def build_link_to(h, path, method: :get, **options, &block)
      own_onclick = options[:onclick]
      merged_options = options.merge(href: path)
      merged_options[:stop_propagation] = true unless options.key?(:stop_propagation)
      merged_options[:onclick] = ->(event) {
        call_event_handler(own_onclick, event) if own_onclick
        if method.to_s.downcase.to_sym == :get
          handle_link_click(path)
        else
          handle_link_with_method(path, method)
        end
      }
      h.a(merged_options, &block)
    end

    # As build_link_to: the click stops here, and an onclick: of the
    # caller runs before the request.
    def build_button_to(h, path, method: :post, **options, &block)
      own_onclick = options[:onclick]
      merged_options = options.merge(type: options[:type] || "button")
      merged_options[:stop_propagation] = true unless options.key?(:stop_propagation)
      merged_options[:onclick] = ->(event) {
        call_event_handler(own_onclick, event) if own_onclick
        handle_link_with_method(path, method)
      }
      h.button(merged_options, &block)
    end

    private

    # Normalize state value for storage. Primitives are already auto-
    # converted to Ruby native values by picoruby-wasm, so only composite
    # JS::Object values (array / plain object / function / symbol / bigint)
    # and nested Ruby collections need handling here.
    def normalize_state_value(value)
      case value
      when Hash
        normalized = {} #: Hash[untyped, untyped]
        value.each { |k, v| normalized[k] = normalize_state_value(v) }
        normalized
      when Array
        value.map { |v| normalize_state_value(v) }
      when JS::Object
        if value.typeof == :array
          value.to_a.map { |v| normalize_state_value(v) }
        else
          value
        end
      else
        value
      end
    end

    # Re-render component (called by update)
    def re_render
      return unless @mounted

      render_update
      notify_mounted_children
    end

    # Bring the DOM to the state of now. @vdom is assigned here, before
    # any hook runs: a hook may suspend its task, and a render that runs
    # meanwhile must diff against the vdom of the DOM as it is.
    def render_update
      new_vdom = build_vdom
      patches = VDOM::Differ.diff(@vdom, new_vdom)

      # Always cleanup and rebind events to avoid stale event listeners
      cleanup_events

      unless patches.empty?
        new_dom_element = VDOM::Patcher.new(nil, @runtime, error_boundary_for_children).apply(@dom_element, patches)
        # apply returns JS::Object (it must accept text-node patches), but
        # the component's root is always an Element. Narrow to JS::Element.
        @dom_element = new_dom_element if new_dom_element.is_a?(JS::Element)
      end

      bind_events(@dom_element, new_vdom)
      collect_refs(@dom_element, new_vdom)
      collect_child_components(new_vdom)
      @vdom = new_vdom
    end

    # Mark the children the last render added as mounted and call their
    # component_mounted. A hook may suspend its task, and another render
    # may run meanwhile. That render calls the hooks of the children it
    # finds unmounted, so they are skipped here; so is a child it removed.
    def notify_mounted_children
      children = @child_components
      i = 0
      while i < children.length
        child = children[i]
        i += 1
        next if child.mounted
        next if child.discarded?
        next unless children.equal?(@child_components) || child_component?(child)
        child.mounted = true
        child.run_component_mounted
      end
    end

    # The stop_propagation prop of an element: true stops every event the
    # element has a handler for, a Symbol or a String names one event
    # (:click), and an Array names several.
    def stops_propagation?(setting, event_name)
      return false unless setting
      return true if setting == true
      if setting.is_a?(Array)
        i = 0
        while i < setting.length
          return true if setting[i].to_s.downcase == event_name
          i += 1
        end
        return false
      end
      setting.to_s.downcase == event_name
    end

    # Call a handler as bind_events does: a Symbol names a method of the
    # component, a Method or a Proc takes the event when it has a parameter.
    def call_event_handler(handler, event)
      if handler.is_a?(Symbol)
        send(handler, event)
      elsif handler.arity == 0
        handler.call
      else
        handler.call(event)
      end
    end

    def child_component?(component)
      children = @child_components
      i = 0
      while i < children.length
        return true if children[i].equal?(component)
        i += 1
      end
      false
    end

    # True while this task runs the hooks that follow a render of this
    # component (see run_update_hooks).
    def update_hooks_running_in?(task)
      tasks = @update_hook_tasks
      i = 0
      while i < tasks.length
        return true if tasks[i].equal?(task)
        i += 1
      end
      false
    end

    # The hooks after a render: component_mounted of the children the
    # render added, then component_updated. The component is not updating
    # here. A hook may suspend its task (a child that fetches in
    # component_mounted), and a patch from another task then renders at
    # once. A patch from this task, that is from inside a hook, waits for
    # the hooks to end: patch renders it in its next round.
    def run_update_hooks(task)
      @update_hook_tasks << task
      begin
        notify_mounted_children
        run_component_updated if @mounted
      ensure
        tasks = @update_hook_tasks
        i = 0
        while i < tasks.length
          if tasks[i].equal?(task)
            tasks.delete_at(i)
            break
          end
          i += 1
        end
      end
    end

    # Add data-component attribute to the root element
    def add_data_component_attribute(vnode)
      return unless vnode.is_a?(VDOM::Element)
      vnode.props[:'data-component'] = self.class.to_s
      vnode.props[:'data-component-id'] = @__debug_id__.to_s if @__debug_id__
    end

    # Normalize render result to VNode
    def normalize_vnode(value)
      case value
      when VDOM::VNode
        _ = value
      when String
        VDOM::Text.new(value)
      when Integer, Float
        VDOM::Text.new(value.to_s)
      when Array
        # Arrays are typically return values from iterators like .each or .map
        # The elements have already been added to @current_children during iteration
        # Return nil to avoid duplicate rendering
        nil
      when nil
        VDOM::Text.new("")
      when Class
        # If it's a component class, create a component VNode
        if value.ancestors.include?(Funicular::Component)
          VDOM::Component.new(value, {}) # steep:ignore ArgumentTypeMismatch
        else
          VDOM::Text.new(value.to_s)
        end
      else
        VDOM::Text.new(value.to_s)
      end
    end

    # Lightweight structural check: the root tag of the freshly built VDOM
    # must match the server-rendered element. A mismatch means server and
    # client disagree (nondeterministic render or stale state); the caller
    # falls back to a full client render.
    def hydration_match?(vnode, dom_element)
      return true unless vnode.is_a?(VDOM::Element)
      actual = dom_element[:tagName]
      return true unless actual  # non-element node; let later steps surface issues
      vnode.tag.to_s.downcase == actual.to_s.downcase
    end

    # Emit a development-only warning describing a hydration mismatch. Uses
    # puts so the message reaches the browser console (same idiom as the
    # ErrorBoundary logger), and is silent in production.
    def warn_hydration_mismatch(vnode, dom_element)
      return unless Funicular.env.development?
      expected = vnode.is_a?(VDOM::Element) ? vnode.tag.to_s.downcase : vnode.class.to_s
      got = dom_element[:tagName].to_s.downcase
      puts "[Funicular] Hydration mismatch: expected <#{expected}>, found <#{got}>; " \
           "falling back to full client render"
    end

    # Recover from a hydration mismatch by rendering a fresh DOM tree and
    # swapping it in for the server-rendered node. Mirrors mount, minus the
    # appendChild: the stale node already has a place in the document, so we
    # replaceChild instead.
    def full_render_fallback(new_vdom, server_dom)
      fresh = VDOM::Renderer.new(nil, @runtime, error_boundary_for_children).render(new_vdom)
      parent = server_dom.parentNode
      parent.replaceChild(fresh, server_dom) if parent
      bind_events(fresh, new_vdom)
      collect_refs(fresh, new_vdom)
      collect_child_components(new_vdom)
      fresh
    end

    # Walk the VDOM and existing DOM in parallel to hydrate nested components.
    # Uses the same positional indexing as bind_events/collect_refs so the
    # three walks agree on which DOM node maps to which vnode.
    def hydrate_child_components(vnode, dom_element)
      return unless vnode.is_a?(VDOM::Element)
      return unless dom_element

      dom_children = VDOM.child_nodes(dom_element)
      skipped = 0
      previous_text = false
      vnode.children.each_with_index do |child, index|
        text = VDOM.text(child)
        child_dom = dom_children[index + skipped]
        if text && child_dom && child_dom[:nodeType] == 8
          if text.empty?
            dom_element.replaceChild(dom_element[:ownerDocument].createTextNode(''), child_dom)
          elsif previous_text
            dom_element.removeChild(child_dom)
            skipped += 1
            child_dom = dom_children[index + skipped]
          end
        end
        previous_text = !text.to_s.empty?
        next unless child_dom

        if child.is_a?(VDOM::Component)
          instance = child.component_class.new(child.props)
          instance.runtime = child.runtime || @runtime
          instance.error_boundary = error_boundary_for_children
          instance.children = child.children
          child.instance = instance
          instance.hydrate_as_child(child_dom)
        elsif child.is_a?(VDOM::Element)
          hydrate_child_components(child, child_dom)
        end
      end
    end

    # Collect child component instances from VDOM tree
    def collect_child_components(vnode)
      @child_components = [] #: Array[Funicular::Component]
      collect_child_components_recursive(vnode, @child_components)
    end

    def collect_child_components_recursive(vnode, components)
      if vnode.is_a?(VDOM::Component)
        components << vnode.instance if vnode.instance
        # Recursively collect from child component's vdom
        if vnode.instance && vnode.instance.vdom
          collect_child_components_recursive(vnode.instance.vdom, components)
        end
      elsif vnode.is_a?(VDOM::Element)
        vnode.children&.each do |child|
          # @type var child: VDOM::VNode
          collect_child_components_recursive(child, components)
        end
      end
    end

    def collect_form_data(event, model_key)
      form_data = collect_dom_form_data(event)
      return form_data unless form_data.empty?

      collect_state_form_data(model_key)
    end

    def collect_dom_form_data(event)
      form = event_target(event)
      return {} unless form

      elements = form[:elements]
      return {} unless elements

      data = {} #: Hash[Symbol, untyped]
      length_value = elements[:length]
      length = length_value ? length_value.to_i : 0
      i = 0
      while i < length
        field = elements[i]
        add_form_field_value(data, field) if field
        i += 1
      end
      data
    end

    def event_target(event)
      event[:target]
    rescue
      nil
    end

    def add_form_field_value(data, field)
      name = field[:name].to_s
      return if name.empty?

      type = field[:type].to_s.downcase
      return if %w[submit button reset].include?(type)
      return if type == "radio" && !field[:checked]

      value = if type == "checkbox"
        field[:checked]
      elsif type == "file"
        field[:files]
      else
        field[:value]
      end

      data[name.to_sym] = value
    end

    def collect_state_form_data(model_key)
      model_data = state[model_key]
      if model_data.is_a?(Hash)
        model_data
      elsif model_data.respond_to?(:instance_variables)
        data = {} #: Hash[Symbol, untyped]
        model_data.instance_variables.each do |var|
          key = var.to_s.sub('@', '').to_sym
          data[key] = model_data.instance_variable_get(var)
        end
        data
      else
        {} #: Hash[Symbol, untyped]
      end
    end

    # Handle router navigation (navigate using History API)
    def handle_link_click(path)
      @runtime.router&.navigate(path)
    end

    # Handle link action via Fetch API
    def handle_link_with_method(path, method)
      # Call appropriate HTTP method
      case method.to_s.downcase.to_sym
      when :get
        HTTP.get(path) { |response| handle_link_response(response, path, method) }
      when :post
        HTTP.post(path) { |response| handle_link_response(response, path, method) }
      when :put
        HTTP.put(path) { |response| handle_link_response(response, path, method) }
      when :patch
        HTTP.patch(path) { |response| handle_link_response(response, path, method) }
      when :delete
        HTTP.delete(path) { |response| handle_link_response(response, path, method) }
      else
        raise "Unsupported HTTP method: #{method}"
      end
    end

    # Handle response from link action (can be overridden by subclasses)
    def handle_link_response(response, path, method)
      if response.error?
        puts "Link action failed (#{method.to_s.upcase} #{path}): #{response.error_message}"
      end
    end

    # Transition Helpers
    # These methods provide a declarative way to animate element removal/addition
    # using CSS transitions, inspired by Vue.js and Alpine.js transition systems

    # Remove an element via CSS transition animation
    #
    # @param element_id [String] DOM element ID (without '#' prefix)
    # @param from [String] CSS classes to remove before animation
    # @param to [String] CSS classes to add for leave animation
    # @param duration [Integer] Animation duration in milliseconds (default: 300)
    # @param callback [Proc] Block called after animation completes
    #
    # @example Remove message with fade out
    #   remove_via("message-123",
    #     "opacity-100 max-h-screen"
    #     "opacity-0 max-h-0",
    #     duration: 500,
    #   ) do
    #     patch(messages: updated_messages)
    #   end
    def remove_via(element_id, from, to, duration: 300, &callback)
      element = JS.document.getElementById(element_id)

      unless element
        callback.call if callback
        return
      end

      element.classList.remove(*from.split(" ")) unless from.empty?
      element.classList.add(*to.split(" ")) unless to.empty?

      JS.global.setTimeout(duration) do
        callback&.call
      end
    end

    # Add an element via CSS transition animation
    #
    # @param element_id [String] DOM element ID (without '#' prefix)
    # @param from [String] CSS classes to remove before animation
    # @param to [String] CSS classes to add for leave animation
    # @param duration [Integer] Animation duration in milliseconds (default: 300)
    # @param callback [Proc] Block called after animation completes
    #
    # @example Add message with fade in
    #   add_via("message-456",
    #     "opacity-0 scale-95",
    #     "opacity-100 scale-100",
    #     duration: 300
    #   )
    def add_via(element_id, from, to, duration: 300, &callback)
      element = JS.document.getElementById(element_id)

      unless element
        callback.call if callback
        return
      end

      element.classList.add(*from.split(" ")) unless from.empty?

      sleep_ms 10

      element.classList.remove(*from.split(" ")) unless from.empty?
      element.classList.add(*to.split(" ")) unless to.empty?

      JS.global.setTimeout(duration) do
        callback&.call
      end
    end
  end
end
