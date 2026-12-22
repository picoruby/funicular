module Funicular
  class Router
    attr_reader :routes, :current_path, :url_helpers, :route_helpers, :current_route, :current_layouts

    # The query string of the current location with its "?", or "".
    # The path decides which page is mounted; the query is data for that
    # page. A navigation that changes only the query keeps the page
    # instance and gives it new props (see handle_route_change).
    attr_reader :current_search

    # The exception of the page that did not mount, while the error page
    # is in its place. nil when the page is there.
    attr_reader :page_error

    # The boundary around the page that the router mounted (around the
    # outermost layout, when the route has layouts). After the mount, an
    # exception of a render or a hook below it puts the error page in the
    # place of the page, as an exception of the mount does: a patch that
    # an event handler, a timer or a callback started is the same as the
    # first render. An ErrorBoundary nearer to the component that raised
    # takes the exception first.
    #
    # The boundary is off while the router mounts or patches the page
    # itself: the router has its own rescue there.
    class PageBoundary
      def initialize(router)
        @router = router
        @on = false
      end

      def on
        @on = true
      end

      def off
        @on = false
      end

      # True when the error page is there (Component#hand_to_error_boundary).
      def show_error(error, error_info = nil)
        return false unless @on
        @on = false
        @router.show_page_error(self, error)
      end
    end

    def initialize(container)
      @page_error = nil
      @page_boundary = nil
      @error_page_class = nil
      @not_found_class = nil
      @not_found_layouts = [] #: Array[singleton(Component)]
      @container = container
      @routes = []
      @default_route = nil
      @current_component = nil
      @current_path = nil
      @current_search = ""
      @current_route = nil
      @current_layouts = []
      @layout_stack = [] #: Array[singleton(Component)]
      @layout_root = nil
      @popstate_callback_id = nil
      @beforeunload_callback_id = nil
      @url_helpers = Module.new
      @route_helpers = Object.new
      @route_helpers.extend(@url_helpers)
      @runtime = Funicular::Runtime.new(self)
    end

    # Rails-style DSL methods
    def get(path, to:, as: nil, constraints: nil)
      add_route_with_method(:get, path, to, as, constraints)
    end

    def post(path, to:, as: nil, constraints: nil)
      add_route_with_method(:post, path, to, as, constraints)
    end

    def put(path, to:, as: nil, constraints: nil)
      add_route_with_method(:put, path, to, as, constraints)
    end

    def patch(path, to:, as: nil, constraints: nil)
      add_route_with_method(:patch, path, to, as, constraints)
    end

    def delete(path, to:, as: nil, constraints: nil)
      add_route_with_method(:delete, path, to, as, constraints)
    end

    # Add a route (backward compatibility)
    def add_route(path, component_class, as: nil, constraints: nil)
      add_route_with_method(:get, path, component_class, as, constraints)
    end

    # Set default route (used when path is empty)
    def set_default(path)
      @default_route = path
    end

    def layout(component_class)
      @layout_stack.push(component_class)
      yield
    ensure
      @layout_stack.pop
    end

    # The component that takes the place of a page that raised in its
    # render or its mount. The layouts stay. Without this call it is
    # Funicular::ErrorPage.
    #
    #   router.error_page(MyErrorPage)
    #
    # The component gets these props:
    #   error:    the exception
    #   place:    "CellPicker (render)", the component it came up in, or nil
    #   location: the path with its query
    #   retry:    a Proc that mounts the page again
    def error_page(component_class)
      @error_page_class = component_class
    end

    def error_page_class
      @error_page_class || Funicular::ErrorPage
    end

    def error_page_props
      error = @page_error
      {
        error: error,
        place: error ? Funicular.component_error_place(error) : nil,
        location: current_location,
        retry: -> { retry_page }
      }
    end

    # The page for a path that no route matches. Without this call it is
    # Funicular::NotFoundPage, with no layout.
    #
    #   router.layout(AppLayout) do
    #     router.get("/chat", to: ChatPage)
    #     router.not_found(NotFoundPage)   # under AppLayout
    #   end
    #
    # The layouts are the ones of the place of the call: inside a layout
    # block the page shows under those layouts, outside of it alone. A
    # path has no route here, so nothing else tells the layouts.
    #
    # The component gets the prop location: the path with its query.
    def not_found(component_class)
      @not_found_class = component_class
      @not_found_layouts = @layout_stack.dup
    end

    def not_found_class
      @not_found_class || Funicular::NotFoundPage
    end

    # Mount the page of the current location again.
    def retry_page
      unmount_current_component
      handle_route_change
    end

    def current_component
      layout_root = @layout_root
      route = @current_route
      return @current_component unless layout_root && route

      instance = layout_root #: Component?
      chain = (@current_layouts[1..-1] || []) + [route[0]]
      chain.each do |klass|
        return nil unless instance
        instance = find_component_instance(instance.vdom, klass)
      end
      instance
    end

    # The current path with its query ("/drawings?open=2"), nil before the
    # first route. Layouts get it as __route__, so a change of the query
    # reaches the page through every layout.
    def current_location
      path = @current_path
      return nil unless path
      "#{path}#{@current_search}"
    end

    # Resolve a path to [component_class, params] without any DOM/JS work.
    # Public entry point used by server-side rendering. A query in the
    # path ("/drawings?open=2") joins the params, as in the browser.
    def match(path)
      cut = path.index("?")
      return find_route(path) unless cut

      component_class, params = find_route(path[0, cut].to_s)
      [component_class, params_with_query(params, path[cut..-1].to_s)]
    end

    # Start listening to popstate
    #
    # When hydrate is true and the container already holds server-rendered
    # markup, the initial route hydrates that DOM instead of mounting fresh.
    def start(hydrate: false)
      # No browser history on the server.
      return if Funicular.server?

      @hydrate_initial = hydrate

      # Clean up existing listeners if any (prevents duplicate registration)
      if @popstate_callback_id
        JS::Object.removeEventListener(@popstate_callback_id)
        @popstate_callback_id = nil
      end
      if @beforeunload_callback_id
        JS::Object.removeEventListener(@beforeunload_callback_id)
        @beforeunload_callback_id = nil
      end

      # Set up popstate listener. The history entry has already moved by
      # the time popstate fires; when the current component's navigation
      # guard vetoes leaving, push the guarded path back (the one thing
      # popstate cannot cancel).
      @popstate_callback_id = JS.global.addEventListener('popstate') do |event|
        if leave_allowed?
          handle_route_change
        elsif (guarded_path = current_location)
          # Local binding: the type checker does not narrow ivars
          # through elsif.
          JS.global.history.pushState(JS::Bridge.to_js({}), '', guarded_path)
        end
      end

      # Reload / tab close: ask through the browser's native dialog when
      # a guard is active. sync: the decision must be made on the JS
      # event dispatch stack, so the guard must not suspend.
      @beforeunload_callback_id = JS.global.addEventListener('beforeunload', sync: true) do |event|
        if current_component&.navigation_guard
          event.preventDefault
          event[:returnValue] = ''
        end
      end

      # Handle initial route. Skip the default-route redirect when hydrating
      # server content: the server already rendered for the current path.
      hydrating_now = @hydrate_initial && Funicular.first_element_child(@container)
      if !hydrating_now && current_location_path == '/' && @default_route
        # Use replaceState to not add a new entry to the history
        JS.global.history.replaceState(JS::Bridge.to_js({}), '', @default_route)
      end
      handle_route_change
    end

    # Stop listening to popstate
    def stop
      if @popstate_callback_id
        JS::Object.removeEventListener(@popstate_callback_id)
        @popstate_callback_id = nil
      end

      if @beforeunload_callback_id
        JS::Object.removeEventListener(@beforeunload_callback_id)
        @beforeunload_callback_id = nil
      end

      unmount_current_component
    end

    # Navigate to a path programmatically using History API. A vetoing
    # navigation guard on the current component cancels the navigation
    # before any history change.
    def navigate(path)
      return unless leave_allowed?
      JS.global.history.pushState(JS::Bridge.to_js({}), '', path)
      # Manually trigger route change because pushState doesn't fire popstate
      handle_route_change
    end

    # Ask the current component's navigation guard whether leaving is
    # allowed; a String from the guard prompts the user via
    # Funicular.confirm. True when no component or no guard.
    def leave_allowed?
      message = current_component&.navigation_guard
      return true unless message
      Funicular.confirm(message)
    end

    # Get current path from location
    def current_location_path
      js_path_obj = JS.global.location.pathname
      path = js_path_obj.to_s
      path.empty? ? '/' : path
    end

    # The query of the location with its "?", "" when there is none.
    def current_location_search
      search = JS.global.location[:search].to_s
      search == "?" ? "" : search
    end

    # The page (or its layouts) raised after its mount, and the
    # PageBoundary around it took the exception: the error page takes the
    # place of the page. The exception is reported already, with its
    # component. False when the boundary is not the one of the page that
    # is there (a page that the router left), or when the error page is
    # there already: the component that raised raises to its caller.
    def show_page_error(boundary, error)
      return false unless @page_boundary.equal?(boundary)
      return false if @page_error
      layouts = @current_layouts
      if layouts.empty?
        page = @current_component
        page.unmount if page && page.mounted
        mount_error_page(error)
      else
        mount_layouts_with_error_page(error, layouts)
      end
      true
    end

    private

    # The params of a page: the query, then the values of the path. A
    # path value wins over a query value of the same name, as in Rails.
    def params_with_query(params, search)
      return params if search.empty?
      Funicular::Query.parse(search).merge(params)
    end

    # Handle route change
    def handle_route_change
      path = current_location_path
      search = current_location_search

      # Hydration only applies to the very first navigation. Consume the flag
      # here so an unmatched initial route does not leave it set for later.
      hydrate_now = @hydrate_initial
      @hydrate_initial = false

      # Find matching route
      route, params = match_route(path)

      if route
        params = params_with_query(params, search)
      else
        # No route matches: the not-found page is the page of this path.
        # It goes the way of any page from here (layouts, the error page,
        # the same path again), so the page before it does not stay under
        # a new URL and the screen is not empty.
        route = not_found_route
        params = { location: "#{path}#{search}" }
        report_no_route(path) unless @current_path == path
      end
      component_class = route[:component]

      if @current_path == path
        # Don't remount if already on this path
        return if @current_search == search
        # Only the query changed: the page stays and gets the new params.
        return if update_current_page(route, params, path, search)
      end

      # A navigation is a new try: the error page of the last one goes.
      @page_error = nil

      return render_with_layouts(route, params, path, hydrate_now, search) unless route[:layouts].empty?

      # Unmount current component
      unmount_current_component

      # Mount new component
      @current_path = path
      @current_search = search
      @current_component = component_class.new(params)
      @current_component.runtime = @runtime
      boundary = new_page_boundary
      @current_component.error_boundary = boundary
      # @type ivar @current_component: Funicular::Component

      server_root = hydrate_now ? Funicular.first_element_child(@container) : nil

      if server_root
        begin
          @current_component.seed_state(Funicular.window_state)
          @current_component.hydrate(server_root)
          boundary.on
          return
        rescue => e
          # Server/client disagreed: discard server DOM and render fresh.
          puts "[Funicular] Hydration failed, falling back to full render: #{e.message}"
          @container[:innerHTML] = ''
          @current_component = component_class.new(params)
          @current_component.runtime = @runtime
          @current_component.error_boundary = boundary
        end
      end

      begin
        @current_component.mount(@container)
        boundary.on
      rescue => e
        mount_error_page(e)
      end
    end

    # A boundary for the page (or the outermost layout) that the router
    # mounts now. It is off until the mount is done.
    def new_page_boundary
      boundary = PageBoundary.new(self)
      @page_boundary = boundary
      boundary
    end

    # The page raised in its render or its mount: the error page takes
    # its place. The exception is reported already, with its component
    # (Funicular.report_component_error). An exception of the error page
    # itself goes on to the caller.
    def mount_error_page(error)
      @page_error = error
      @container[:innerHTML] = ''
      page = error_page_class.new(error_page_props)
      page.runtime = @runtime
      @current_component = page
      page.mount(@container)
    end

    # A navigation on the same path with another query. A bare page keeps
    # its instance: it takes the params as its props and renders (one
    # round of patch, so component_will_update and component_updated
    # run). Under layouts the root renders with the new location, and
    # outlet keeps the page (see Component#outlet). False when no page
    # is mounted to update: the caller mounts one.
    def update_current_page(route, params, path, search)
      # The error page is there, not the page: the caller mounts the page.
      return false if @page_error

      unless route[:layouts].empty?
        layout_root = @layout_root
        return false unless layout_root && layout_root.mounted
        render_with_layouts(route, params, path, false, search)
        return true
      end

      page = @current_component
      return false unless page && page.mounted
      @current_search = search
      page.props = params
      no_state_change = {} #: Hash[Symbol, untyped]
      page.patch(no_state_change)
      true
    end

    def render_with_layouts(route, params, path, hydrate_now, search = "")
      if hydrate_now && Funicular.first_element_child(@container)
        puts '[Funicular] Layouts do not support hydration; rendering fresh.'
        @container[:innerHTML] = ''
      end

      layouts = route[:layouts]
      layout_root = @layout_root
      # Reuse the mounted chain only under the same outermost layout, and
      # only when that root is not mid-render. A page that navigates from
      # component_mounted does so after the root's render (updating? is
      # false in the hooks), so it takes the patch below. A navigation
      # from inside the render itself remounts the chain, which matches
      # what bare routes do.
      reusable = layout_root && layout_root.mounted && !layout_root.updating? &&
                 @current_layouts.first == layouts.first
      unmount_current_component unless reusable

      @current_path = path
      @current_search = search
      @current_route = [route[:component], params]
      @current_layouts = layouts

      begin
        if layout_root && reusable
          # The chain stays, and so does its boundary.
          boundary = @page_boundary
          boundary&.off
          layout_root.patch(__route__: "#{path}#{search}")
        else
          layout_root = layouts.first.new
          layout_root.runtime = @runtime
          boundary = new_page_boundary
          layout_root.error_boundary = boundary
          @layout_root = layout_root
          layout_root.mount(@container)
        end
        boundary&.on
      rescue => e
        # The second failure is one of a layout or of the error page:
        # nothing is left to show.
        raise e if @page_error
        mount_layouts_with_error_page(e, layouts)
      end
    end

    # The layouts mount again, and outlet puts the error page in the place
    # of the page (see Component#outlet). The chain that raised is in an
    # unknown state (a patch stopped in the middle), so it is not used
    # again.
    def mount_layouts_with_error_page(error, layouts)
      @page_error = error
      failed = @layout_root
      begin
        failed.unmount if failed && failed.mounted
      rescue
        nil
      end
      @container[:innerHTML] = ''
      layout_root = layouts.first.new
      layout_root.runtime = @runtime
      # The chain gets a boundary for the next page under the same
      # layout: while the error page is there, the boundary takes
      # nothing (show_page_error).
      boundary = new_page_boundary
      layout_root.error_boundary = boundary
      @layout_root = layout_root
      layout_root.mount(@container)
      boundary.on
    end

    def find_component_instance(vnode, component_class)
      return unless vnode.is_a?(VDOM::Element) || vnode.is_a?(VDOM::Component)
      return vnode.instance if vnode.is_a?(VDOM::Component) && vnode.component_class == component_class

      vnode.children.each do |child|
        found = find_component_instance(child, component_class)
        return found if found
      end
      nil
    end

    # Unmount current component
    def unmount_current_component
      @page_boundary&.off
      @page_boundary = nil
      @current_component&.unmount
      @current_component = nil
      @layout_root&.unmount
      @layout_root = nil
      @current_layouts = []
      @current_route = nil
      @current_path = nil
      @current_search = ""
    end

    private

    def add_route_with_method(method, path, component_class, name = '', constraints = nil)
      pattern_segments = path.split('/').reject { |s| s.empty? }
      route = {
        method: method,
        path: path,
        component: component_class,
        name: name,
        pattern_segments: pattern_segments,
        constraints: constraints || {},
        layouts: @layout_stack.dup
      }
      # @type var route: Funicular::route_definition_t
      @routes << route

      # Generate URL helper if name is provided
      generate_url_helper(name, path) if name
    end

    def generate_url_helper(name, path_pattern)
      helper_method_name = "#{name}_path".to_sym

      # Check for duplicate helper names
      if @url_helpers.instance_methods.include?(helper_method_name)
        raise "URL helper '#{helper_method_name}' is already defined"
      end

      # Extract parameter names from path pattern (without regex)
      param_names = extract_param_names(path_pattern)

      # Define the helper method
      if param_names.empty?
        # No parameters - return static path. A Hash becomes the query:
        # drawings_path(open: 2) -> "/drawings?open=2".
        @url_helpers.module_eval do
          define_method(helper_method_name) do |query = nil|
            Funicular::Query.append(path_pattern, query)
          end
        end
      else
        # With parameters
        @url_helpers.module_eval do
          define_method(helper_method_name) do |*args|
            # A Hash after the path values becomes the query:
            # drawing_path(1, tab: "bom") -> "/drawings/1?tab=bom".
            query = nil
            if args.length == param_names.length + 1 && args.last.is_a?(Hash)
              query = args.last
              args = args[0, param_names.length] || []
            end
            # Handle model objects with id method
            if args.length == 1 && args[0].respond_to?(:id) && param_names.length == 1
              args = [args[0].id]
            elsif args.length != param_names.length
              Kernel.raise ArgumentError, "#{helper_method_name} expects #{param_names.length} argument(s), got #{args.length}"
            end

            result = path_pattern.dup
            param_names.each_with_index do |param, idx|
              result = result.sub(":#{param}", args[idx].to_s)
            end
            Funicular::Query.append(result, query)
          end
        end
      end
    end

    def extract_param_names(path_pattern)
      path_pattern.split('/').select { |s|
        s.start_with?(':')
      }.map {
        |s| s[1..-1]&.to_sym
      }.compact
    end

    # What handle_route_change uses for a path that no route matches.
    def not_found_route
      route = {
        method: :get,
        path: "",
        component: not_found_class,
        name: nil,
        pattern_segments: [],
        constraints: {},
        layouts: @not_found_layouts
      }
      # @type var route: Funicular::route_definition_t
      route
    end

    # One line on the console (console.error in a browser) for each path.
    def report_no_route(path)
      $stderr.puts "[Funicular] No route matches #{path}"
      nil
    rescue
      nil
    end

    def find_route(path)
      route, params = match_route(path)
      [route && route[:component], params]
    end

    def match_route(path)
      path_segments = path.split('/').reject { |s| s.empty? }
      params = {} #: Hash[Symbol, untyped]

      @routes.each do |route|
        pattern_segments = route[:pattern_segments]
        next if pattern_segments.length != path_segments.length

        match = true

        pattern_segments.each_with_index do |pattern_segment, index|
          path_segment = path_segments[index]

          if pattern_segment.start_with?(':')
            param_name = pattern_segment[1..-1]&.to_sym
            if param_name.nil?
              raise "Invalid parameter name in route pattern: #{route[:path]}"
            end
            constraint = route[:constraints][param_name]
            if constraint && !constraint.match?(path_segment)
              match = false
              break
            end
            params[param_name] = path_segment
          elsif pattern_segment != path_segment
            match = false
            break
          end
        end

        return [route, params] if match
      end

      [nil, params] # No route found
    end
  end
end
