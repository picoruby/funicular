class RouterTest < Picotest::Test
  class MyComponent
  end

  def setup
    @container = stub(Object.new) # JS::Object
    @router = Funicular::Router.new(@container)
  end

  # Test route registration
  def test_add_route
    @router.get('/posts', to: MyComponent, as: "posts")
    route = @router.routes.first
    assert_equal('/posts', route[:path])
    assert_equal(MyComponent, route[:component])
    assert_equal(:get, route[:method])
    url_helpers = @router.instance_variable_get(:@url_helpers)
    assert_equal(Module, url_helpers.class)
    assert_equal(true, url_helpers.method_defined?(:posts_path))
  end

  # Test POST method
  def test_post_route
    @router.post('/posts', to: MyComponent, as: "create_post")
    route = @router.routes.first
    assert_equal('/posts', route[:path])
    assert_equal(MyComponent, route[:component])
    assert_equal(:post, route[:method])
    url_helpers = @router.instance_variable_get(:@url_helpers)
    assert_equal(true, url_helpers.method_defined?(:create_post_path))
  end

  # Test PUT method
  def test_put_route
    @router.put('/posts/:id', to: MyComponent, as: "update_post")
    route = @router.routes.first
    assert_equal('/posts/:id', route[:path])
    assert_equal(MyComponent, route[:component])
    assert_equal(:put, route[:method])
    url_helpers = @router.instance_variable_get(:@url_helpers)
    assert_equal(true, url_helpers.method_defined?(:update_post_path))
  end

  # Test PATCH method
  def test_patch_route
    @router.patch('/posts/:id', to: MyComponent, as: "patch_post")
    route = @router.routes.first
    assert_equal('/posts/:id', route[:path])
    assert_equal(MyComponent, route[:component])
    assert_equal(:patch, route[:method])
    url_helpers = @router.instance_variable_get(:@url_helpers)
    assert_equal(true, url_helpers.method_defined?(:patch_post_path))
  end

  # Test DELETE method
  def test_delete_route
    @router.delete('/posts/:id', to: MyComponent, as: "delete_post")
    route = @router.routes.first
    assert_equal('/posts/:id', route[:path])
    assert_equal(MyComponent, route[:component])
    assert_equal(:delete, route[:method])
    url_helpers = @router.instance_variable_get(:@url_helpers)
    assert_equal(true, url_helpers.method_defined?(:delete_post_path))
  end

  # Test URL helper without parameters
  def test_url_helper_without_params
    @router.get('/posts', to: MyComponent, as: "posts")
    url_helpers = @router.instance_variable_get(:@url_helpers)
    helper = Object.new
    helper.extend(url_helpers)
    assert_equal('/posts', helper.posts_path)
    assert_equal('/posts', @router.route_helpers.posts_path)
  end

  # Test URL helper with single parameter
  def test_url_helper_with_single_param
    @router.get('/posts/:id', to: MyComponent, as: "post")
    url_helpers = @router.instance_variable_get(:@url_helpers)
    helper = Object.new
    helper.extend(url_helpers)
    assert_equal('/posts/123', helper.post_path(123))
    assert_equal('/posts/123', @router.route_helpers.post_path(123))
  end

  # Test URL helper with multiple parameters
  def test_url_helper_with_multiple_params
    @router.get('/users/:user_id/posts/:id', to: MyComponent, as: "user_post")
    url_helpers = @router.instance_variable_get(:@url_helpers)
    helper = Object.new
    helper.extend(url_helpers)
    assert_equal('/users/42/posts/123', helper.user_post_path(42, 123))
  end

  # A Hash after the path values becomes the query.
  def test_url_helper_with_a_query
    @router.get('/drawings', to: MyComponent, as: "drawings")
    @router.get('/drawings/:id', to: MyComponent, as: "drawing")
    helpers = @router.route_helpers
    assert_equal('/drawings?open=2', helpers.drawings_path(open: 2))
    assert_equal('/drawings?ids%5B%5D=1&ids%5B%5D=2', helpers.drawings_path(ids: [1, 2]))
    assert_equal('/drawings', helpers.drawings_path({}))
    assert_equal('/drawings/7?tab=bom', helpers.drawing_path(7, tab: "bom"))
    assert_equal('/drawings/7', helpers.drawing_path(7))
  end

  # The entry of server-side rendering: a query joins the params.
  def test_match_with_a_query
    @router.get('/drawings/:id', to: MyComponent)
    component_class, params = @router.match('/drawings/5?tab=bom&ids[]=1')
    assert_equal(MyComponent, component_class)
    assert_equal({ id: '5', tab: 'bom', ids: ['1'] }, params)

    component_class, params = @router.match('/drawings/5')
    assert_equal({ id: '5' }, params)
  end

  # ---- navigation with a query ----

  # A page that records what the router does with it.
  class FakePage
    attr_accessor :runtime, :props, :mounted, :error_boundary
    attr_reader :patched

    def self.made
      @made ||= []
    end

    def initialize(props = {})
      @props = props
      @mounted = false
      @patched = []
      FakePage.made << self
    end

    def mount(_container)
      @mounted = true
    end

    def unmount
      @mounted = false
    end

    def patch(new_state)
      @patched << new_state
    end

    def navigation_guard
      nil
    end
  end

  # location and history as the router reads and writes them.
  def fake_location
    FakePage.made.clear
    JS.global.eval(<<~JS)
      globalThis.location = { pathname: '/', search: '' };
      globalThis.history = {
        pushState: function (state, title, url) {
          const cut = url.indexOf('?');
          globalThis.location = {
            pathname: cut < 0 ? url : url.slice(0, cut),
            search: cut < 0 ? '' : url.slice(cut)
          };
        }
      };
    JS
  end

  def test_query_reaches_the_page_as_props
    fake_location
    @router.get('/drawings', to: FakePage)
    @router.navigate('/drawings?open=1&ids[]=1&ids[]=2')

    assert_equal(1, FakePage.made.size)
    assert_equal({ open: '1', ids: ['1', '2'] }, FakePage.made[0].props)
    assert_equal('/drawings', @router.current_path)
    assert_equal('?open=1&ids[]=1&ids[]=2', @router.current_search)
    assert_equal('/drawings?open=1&ids[]=1&ids[]=2', @router.current_location)
  end

  def test_navigation_that_changes_only_the_query_keeps_the_page
    fake_location
    @router.get('/drawings', to: FakePage)
    @router.navigate('/drawings?open=1')
    page = FakePage.made[0]

    @router.navigate('/drawings?open=2')
    assert_equal(1, FakePage.made.size)
    assert_equal(true, page.mounted)
    assert_equal({ open: '2' }, page.props)
    # One render round, with no change of state.
    assert_equal([{}], page.patched)
    assert_equal('?open=2', @router.current_search)

    # The query goes away: the page stays, with no query in its props.
    @router.navigate('/drawings')
    assert_equal(1, FakePage.made.size)
    assert_equal({}, page.props)
    assert_equal([{}, {}], page.patched)
    assert_equal('', @router.current_search)
  end

  def test_navigation_to_the_same_location_does_nothing
    fake_location
    @router.get('/drawings', to: FakePage)
    @router.navigate('/drawings?open=1')
    @router.navigate('/drawings?open=1')

    assert_equal(1, FakePage.made.size)
    assert_equal([], FakePage.made[0].patched)
  end

  def test_navigation_to_another_path_makes_a_new_page
    fake_location
    @router.get('/drawings/:id', to: FakePage)
    @router.navigate('/drawings/1?tab=bom')
    @router.navigate('/drawings/2?tab=bom')

    assert_equal(2, FakePage.made.size)
    assert_equal(false, FakePage.made[0].mounted)
    assert_equal({ id: '2', tab: 'bom' }, FakePage.made[1].props)
    assert_equal([], FakePage.made[1].patched)
  end

  def test_path_value_wins_over_a_query_value_of_the_same_name
    fake_location
    @router.get('/drawings/:id', to: FakePage)
    @router.navigate('/drawings/5?id=9&tab=bom')

    assert_equal({ id: '5', tab: 'bom' }, FakePage.made[0].props)
  end

  # Test find_route with exact match
  def test_find_route_exact_match
    @router.get('/posts', to: MyComponent)
    component_class, params = @router.send(:find_route, '/posts')
    assert_equal(MyComponent, component_class)
    assert_equal({}, params)
  end

  # Test find_route with parameters
  def test_find_route_with_params
    @router.get('/posts/:id', to: MyComponent)
    component_class, params = @router.send(:find_route, '/posts/123')
    assert_equal(MyComponent, component_class)
    assert_equal({id: '123'}, params)
  end

  # Test find_route with multiple parameters
  def test_find_route_with_multiple_params
    @router.get('/users/:user_id/posts/:id', to: MyComponent)
    component_class, params = @router.send(:find_route, '/users/42/posts/123')
    assert_equal(MyComponent, component_class)
    assert_equal({user_id: '42', id: '123'}, params)
  end

  # Test find_route with no match
  def test_find_route_no_match
    @router.get('/posts', to: MyComponent)
    component_class, params = @router.send(:find_route, '/users')
    assert_equal(nil, component_class)
  end

  # Test set_default method
  def test_set_default
    @router.set_default('/home')
    default_route = @router.instance_variable_get(:@default_route)
    assert_equal('/home', default_route)
  end

  # Test add_route method (backward compatibility)
  def test_add_route_method
    @router.add_route('/about', MyComponent, as: "about")
    route = @router.routes.first
    assert_equal('/about', route[:path])
    assert_equal(MyComponent, route[:component])
    assert_equal(:get, route[:method])
    url_helpers = @router.instance_variable_get(:@url_helpers)
    assert_equal(true, url_helpers.method_defined?(:about_path))
  end

  # Test multiple routes registration
  def test_multiple_routes
    @router.get('/posts', to: MyComponent, as: "posts")
    @router.post('/posts', to: MyComponent, as: "create_post")
    @router.get('/posts/:id', to: MyComponent, as: "post")
    assert_equal(3, @router.routes.length)
    assert_equal(:get, @router.routes[0][:method])
    assert_equal(:post, @router.routes[1][:method])
    assert_equal(:get, @router.routes[2][:method])
  end

  class OuterLayout; end
  class InnerLayout; end

  def test_layout_blocks_record_the_enclosing_chain
    @router.layout(OuterLayout) do
      @router.get('/outer', to: MyComponent, as: 'outer')
      @router.layout(InnerLayout) { @router.get('/inner', to: MyComponent, as: 'inner') }
    end
    assert_raise(RuntimeError) { @router.layout(InnerLayout) { raise 'boom' } }
    @router.get('/bare', to: MyComponent, as: 'bare')

    chains = @router.routes.map { |r| [r[:name], r[:layouts]] }.to_h
    assert_equal({ 'outer' => [OuterLayout], 'inner' => [OuterLayout, InnerLayout], 'bare' => [] }, chains)
  end

  # Stand-in for a mounted layout root: records patch calls and lets the
  # test flip the mid-render flag that Component#patch would set.
  class FakeLayoutRoot
    attr_accessor :runtime, :mounted, :updating, :error_boundary
    # vdom: Router#current_component looks for the page in it (nil here).
    attr_reader :patched, :unmounted, :vdom

    def initialize
      @mounted = false
      @updating = false
      @patched = []
      @unmounted = false
    end

    def updating?
      @updating
    end

    def mount(_container)
      @mounted = true
    end

    def unmount
      @mounted = false
      @unmounted = true
    end

    def patch(new_state)
      @patched << new_state
    end
  end

  def test_navigation_under_the_same_layout_patches_the_mounted_root
    @router.layout(FakeLayoutRoot) do
      @router.get('/a', to: MyComponent)
      @router.get('/b', to: MyComponent)
    end
    route_a, route_b = @router.routes

    @router.send(:render_with_layouts, route_a, {}, '/a', false)
    root = @router.instance_variable_get(:@layout_root)
    assert_equal(true, root.mounted)

    @router.send(:render_with_layouts, route_b, {}, '/b', false)
    assert(root.equal?(@router.instance_variable_get(:@layout_root)))
    assert_equal([{ __route__: '/b' }], root.patched)
    assert_equal('/b', @router.current_path)
    assert_equal([MyComponent, {}], @router.current_route)
  end

  def test_navigation_while_the_root_is_updating_remounts_the_chain
    @router.layout(FakeLayoutRoot) do
      @router.get('/a', to: MyComponent)
      @router.get('/b', to: MyComponent)
    end
    route_a, route_b = @router.routes

    @router.send(:render_with_layouts, route_a, {}, '/a', false)
    root = @router.instance_variable_get(:@layout_root)

    # A page redirecting from component_mounted during the root's re-render:
    # patch would be ignored, so the router must remount instead.
    root.updating = true
    @router.send(:render_with_layouts, route_b, {}, '/b', false)

    new_root = @router.instance_variable_get(:@layout_root)
    assert_equal(true, root.unmounted)
    assert_equal([], root.patched)
    assert(!new_root.equal?(root))
    assert_equal(true, new_root.mounted)
    assert_equal('/b', @router.current_path)
  end

  # Under layouts the root renders with the new location, and outlet
  # keeps the page (the key of the page is its path).
  def test_query_change_under_a_layout_patches_the_root_with_the_location
    fake_location
    @router.layout(FakeLayoutRoot) do
      @router.get('/a', to: MyComponent)
    end

    @router.navigate('/a?x=1')
    root = @router.instance_variable_get(:@layout_root)
    assert_equal(true, root.mounted)
    assert_equal([MyComponent, { x: '1' }], @router.current_route)

    @router.navigate('/a?x=2')
    assert(root.equal?(@router.instance_variable_get(:@layout_root)))
    assert_equal([{ __route__: '/a?x=2' }], root.patched)
    assert_equal([MyComponent, { x: '2' }], @router.current_route)
    assert_equal('/a?x=2', @router.current_location)

    @router.navigate('/a?x=2')
    assert_equal(1, root.patched.size)
  end
end
