# Tests for Component#patch while the component is updating.
#
# A component is mounted on a small fake DOM (FAKE_DOM below) under
# Node, so the whole path runs: build_vdom, the Differ, the Patcher,
# bind_events and the lifecycle hooks. picoruby-wasm makes a JS::Element
# of an instance of the global Element or Document, so the fake defines
# both.
#
# The case from the field: a child loads its data in component_mounted.
# The fetch suspends the task, and that task is the one inside the
# parent's patch. A patch from another task (an input event) arrived
# while the parent was updating and was dropped without a trace.

class ComponentPatchTest < Picotest::Test
  FAKE_DOM = <<~'FUNICULAR_FAKE_DOM'
    (function () {
      class FakeNode extends EventTarget {
        constructor(doc) {
          super();
          this.ownerDocument = doc;
          this.parentNode = null;
          this.childNodes = [];
        }
        get parentElement() { return this.parentNode; }
        _detach() {
          const parent = this.parentNode;
          if (!parent) return;
          const i = parent.childNodes.indexOf(this);
          if (i >= 0) parent.childNodes.splice(i, 1);
          this.parentNode = null;
        }
        appendChild(node) {
          node._detach();
          node.parentNode = this;
          this.childNodes.push(node);
          return node;
        }
        insertBefore(node, ref) {
          node._detach();
          const i = ref ? this.childNodes.indexOf(ref) : -1;
          node.parentNode = this;
          if (i < 0) this.childNodes.push(node);
          else this.childNodes.splice(i, 0, node);
          return node;
        }
        removeChild(node) {
          node._detach();
          return node;
        }
        // Only what the router does with it: innerHTML = '' empties.
        set innerHTML(html) {
          while (this.childNodes.length) this.childNodes[0]._detach();
        }
        replaceChild(node, old) {
          node._detach();
          const i = this.childNodes.indexOf(old);
          if (i < 0) return old;
          this.childNodes[i] = node;
          node.parentNode = this;
          old.parentNode = null;
          return old;
        }
        get textContent() {
          return this.childNodes.map(function (n) {
            return n.nodeType === 3 ? n.nodeValue : n.textContent;
          }).join('');
        }
        _find(id) {
          for (const n of this.childNodes) {
            if (n.nodeType !== 1) continue;
            if (n.attributes.id === id) return n;
            const found = n._find(id);
            if (found) return found;
          }
          return null;
        }
      }
      class FakeText extends FakeNode {
        constructor(doc, text) {
          super(doc);
          this.nodeType = 3;
          this.nodeValue = text;
        }
      }
      globalThis.Element = class Element extends FakeNode {
        constructor(doc, tag, namespace) {
          super(doc);
          this.nodeType = 1;
          this.namespaceURI = namespace || 'http://www.w3.org/1999/xhtml';
          // As a browser does: only an HTML element has an upper case name.
          this.tagName = namespace ? String(tag) : String(tag).toUpperCase();
          this.attributes = {};
        }
        setAttribute(name, value) { this.attributes[name] = String(value); }
        removeAttribute(name) { delete this.attributes[name]; }
        getAttribute(name) {
          return name in this.attributes ? this.attributes[name] : null;
        }
      };
      globalThis.Document = class Document extends FakeNode {
        constructor() {
          super(null);
          this.nodeType = 9;
          this.ownerDocument = this;
          this.body = new Element(this, 'body');
          this.appendChild(this.body);
        }
        get activeElement() { return null; }
        createElement(tag) { return new Element(this, tag); }
        createElementNS(namespace, tag) { return new Element(this, tag, namespace); }
        createTextNode(text) { return new FakeText(this, text); }
        getElementById(id) { return this._find(id); }
      };
      globalThis.document = new Document();
      // One click as a browser delivers it: to the target, then to every
      // ancestor, until a listener stops the propagation. An EventTarget
      // has no tree, so the walk is here. cancelBubble is true once
      // stopPropagation ran.
      globalThis.bubbleClick = function (id) {
        let node = document.getElementById(id);
        while (node) {
          const event = new Event('click');
          node.dispatchEvent(event);
          if (event.cancelBubble) break;
          node = node.parentNode;
        }
      };
    })();
  FUNICULAR_FAKE_DOM

  def setup
    JS.global.eval(FAKE_DOM)
    define_components
    $cpt_log = []
    $cpt_renders = 0
  end

  def define_components
    return if Object.const_defined?(:CptParent)

    # Suspends in component_mounted, as a child that fetches there does.
    Object.const_set(:CptSlowChild, Class.new(Funicular::Component))
    CptSlowChild.class_eval do
      def component_mounted
        $cpt_log << :child_mounted_begin
        JS.global.eval("new Promise((r) => setTimeout(r, 60))").await
        $cpt_log << :child_mounted_end
      end

      def render
        span(id: "child") { "child" }
      end
    end

    Object.const_set(:CptParent, Class.new(Funicular::Component))
    CptParent.class_eval do
      def initialize_state
        { show: false, note: "" }
      end

      def render
        div do
          span(id: "echo") { state[:note] }
          component(CptSlowChild) if state[:show]
        end
      end
    end

    # Calls back into its parent from component_mounted, in the same task.
    Object.const_set(:CptEagerChild, Class.new(Funicular::Component))
    CptEagerChild.class_eval do
      def component_mounted
        props[:on_ready].call
      end

      def render
        span(id: "eager") { "eager" }
      end
    end

    Object.const_set(:CptHost, Class.new(Funicular::Component))
    CptHost.class_eval do
      def initialize_state
        { show: false, ready: "no" }
      end

      def ready
        $cpt_log << updating?
        patch(ready: "yes")
      end

      def render
        div do
          span(id: "ready") { state[:ready] }
          component(CptEagerChild, on_ready: method(:ready)) if state[:show]
        end
      end
    end

    # Has a suspense resource that the test resolves when it wants to.
    Object.const_set(:CptSuspended, Class.new(Funicular::Component))
    CptSuspended.class_eval do
      use_suspense :data, ->(resolve, reject) { $cpt_resolve = resolve }

      def initialize_state
        { show: false }
      end

      def render
        div do
          render_suspense(:data, fallback: -> { span(id: "data") { "loading" } }) do
            span(id: "data") { "loaded" }
          end
          component(CptSlowChild) if state[:show]
        end
      end
    end

    Object.const_set(:CptProbe, Class.new(Funicular::Component))
    CptProbe.class_eval do
      def component_mounted
        $cpt_log << :probe_mounted
      end

      def render
        span(id: "probe") { "probe" }
      end
    end

    # A slow child first, then a child whose hook must wait for it.
    Object.const_set(:CptPair, Class.new(Funicular::Component))
    CptPair.class_eval do
      def initialize_state
        { show: false }
      end

      def render
        div do
          if state[:show]
            component(CptSlowChild)
            component(CptProbe)
          end
        end
      end
    end

    # A child with a state of its own and a handler from its parent.
    Object.const_set(:CptCounter, Class.new(Funicular::Component))
    CptCounter.class_eval do
      def initialize_state
        { count: 0 }
      end

      def component_mounted
        $cpt_log << :counter_mounted
      end

      def render
        $cpt_renders += 1
        div do
          span(id: "count") { state[:count].to_s }
          span(id: "label") { props[:label].to_s }
          button(id: "inc", onclick: -> { patch(count: state[:count] + 1) }) { "+" }
          button(id: "pick", onclick: props[:on_pick]) { "pick" }
        end
      end
    end

    # Gives the child a handler: a lambda (a new one in each render) or
    # a Method (equal in each render), with or without preserve.
    Object.const_set(:CptOwner, Class.new(Funicular::Component))
    CptOwner.class_eval do
      def initialize_state
        { n: 0, label: "a" }
      end

      def pick
        $cpt_log << "picked by method"
      end

      def render
        # The lambda keeps the n of its render, so the log tells which
        # render's lambda ran.
        n = state[:n]
        on_pick = if props[:handler] == :method
          method(:pick)
        else
          -> { $cpt_log << "picked:#{n}" }
        end
        div do
          span(id: "n") { state[:n].to_s }
          if props[:preserve]
            component(CptCounter, on_pick: on_pick, label: state[:label], preserve: true)
          else
            component(CptCounter, on_pick: on_pick, label: state[:label])
          end
        end
      end
    end

    # Derives a value in component_updated and stores it: the patch has
    # a condition, so the second update finds nothing to change.
    Object.const_set(:CptMeasured, Class.new(Funicular::Component))
    CptMeasured.class_eval do
      def initialize_state
        { text: "a", width: 10 }
      end

      def component_updated
        $cpt_log << :updated
        width = state[:text].length * 10
        patch(width: width) unless state[:width] == width
      end

      def render
        span(id: "width") { state[:width].to_s }
      end
    end

    # Patches in component_updated with no condition: it never settles.
    Object.const_set(:CptRunaway, Class.new(Funicular::Component))
    CptRunaway.class_eval do
      def initialize_state
        { n: 0 }
      end

      def component_updated
        patch(n: state[:n] + 1)
      end

      def render
        span(id: "n") { state[:n].to_s }
      end
    end

    # A child with an SVG element as its root.
    Object.const_set(:CptBar, Class.new(Funicular::Component))
    CptBar.class_eval do
      def render
        svg_tag(:g, id: "bar-#{props[:n]}") do |s|
          s.rect(id: "bar-rect-#{props[:n]}", height: props[:n])
        end
      end
    end

    # A chart: every click adds one <rect> and one child component.
    Object.const_set(:CptChart, Class.new(Funicular::Component))
    CptChart.class_eval do
      def initialize_state
        { bars: 1, link: false }
      end

      def render
        div(id: "chart", onclick: -> { patch(bars: state[:bars] + 1, link: true) }) do
          svg(id: "svg", viewBox: "0 0 10 10") do |s|
            state[:bars].times do |n|
              s.rect(id: "rect-#{n}", x: n)
              component(CptBar, n: n)
            end
            s.foreignObject(id: "foreign") do
              span(id: "html-in-svg") { "html" }
            end
            # An <a> of SVG takes the place of a <text> on the first click.
            if state[:link]
              s.a(id: "swap", href: "/x") { "link" }
            else
              s.text(id: "swap") { "text" }
            end
          end
          a(id: "html-a", href: "/y") { "html link" }
        end
      end
    end
  end

  # A table row with a handler, and controls in it.
  def define_row_components
    return if Object.const_defined?(:CptRow)

    Object.const_set(:CptRow, Class.new(Funicular::Component))
    CptRow.class_eval do
      def initialize_state
        { stop: true }
      end

      def render
        div(id: "row", onclick: -> { $cpt_log << :row }) do
          button(id: "plain", onclick: -> { $cpt_log << :plain }) { "plain" }
          button(id: "stop", onclick: -> { $cpt_log << :stop },
                 stop_propagation: state[:stop]) { "stop" }
          button(id: "stop-click", onclick: -> { $cpt_log << :stop_click },
                 stop_propagation: :click) { "stop click" }
          button(id: "stop-other", onclick: -> { $cpt_log << :stop_other },
                 stop_propagation: [:keydown, :input]) { "stop other" }
          link_to("/next", id: "link", onclick: ->(event) { $cpt_log << [:link, event[:type]] }) { "link" }
          link_to("/next", id: "open-link", stop_propagation: false) { "open link" }
          button_to("/rows/1", id: "button-to", onclick: -> { $cpt_log << :button_to }) { "button" }
          button(id: "toggle", onclick: -> { patch(stop: false) }, stop_propagation: true) { "toggle" }
        end
      end

      # No router and no HTTP in this test: record the call.
      def handle_link_click(path)
        $cpt_log << [:navigate, path]
      end

      def handle_link_with_method(path, method)
        $cpt_log << [:request, method, path]
      end
    end

    # The inner handler unmounts the component; the outer one reads state.
    Object.const_set(:CptLeaving, Class.new(Funicular::Component))
    CptLeaving.class_eval do
      def initialize_state
        { rows: [1] }
      end

      def render
        div(id: "outer", onclick: -> { $cpt_log << [:outer, state[:rows].length] }) do
          button(id: "leave", onclick: -> { $cpt_log << :leave; unmount }) { "leave" }
        end
      end
    end
  end

  def bubble_click(id)
    JS.global.eval("bubbleClick('#{id}')")
    wait(20)
  end

  SVG_NAMESPACE = "http://www.w3.org/2000/svg"
  HTML_NAMESPACE = "http://www.w3.org/1999/xhtml"

  def namespace_of(id)
    JS.global.eval("document.getElementById('#{id}').namespaceURI").to_s
  end

  def tag_name_of(id)
    JS.global.eval("document.getElementById('#{id}').tagName").to_s
  end

  def mount(component_class, props = {})
    component = component_class.new(props)
    component.mount(JS.global.eval("document.body"))
    component
  end

  # --- an exception names its component on the standard error -----------

  # Stands in for $stderr and keeps what it gets.
  class StderrSpy
    attr_reader :lines

    def initialize
      @lines = []
    end

    def puts(*args)
      args.each { |arg| @lines << arg.to_s }
      nil
    end
  end

  def define_broken_components
    return if Object.const_defined?(:CptBroken)

    Object.const_set(:CptBroken, Class.new(Funicular::Component))
    CptBroken.class_eval do
      def render
        raise ArgumentError, "no such tag"
      end
    end

    Object.const_set(:CptAroundBroken, Class.new(Funicular::Component))
    CptAroundBroken.class_eval do
      def render
        div { component(CptBroken) }
      end
    end

    Object.const_set(:CptBrokenRoot, Class.new(Funicular::Component))
    CptBrokenRoot.class_eval do
      def render
        div { component(CptAroundBroken) }
      end
    end

    Object.const_set(:CptBrokenLater, Class.new(Funicular::Component))
    CptBrokenLater.class_eval do
      def initialize_state
        { broken: false }
      end

      def render
        raise "broken on update" if state[:broken]
        div { "fine" }
      end
    end
  end

  # The lines that the block sends to the standard error, and the
  # exception it raises.
  def stderr_of
    define_broken_components
    stderr = $stderr
    spy = StderrSpy.new
    $stderr = spy
    raised = nil
    begin
      yield
    rescue => e
      raised = e
    end
    [spy.lines, raised]
  ensure
    $stderr = stderr
  end

  def test_a_render_error_names_the_innermost_component_one_time
    lines, raised = stderr_of { mount(CptBrokenRoot) }
    assert_equal("no such tag", raised ? raised.message : nil)
    assert_equal(["[Funicular] CptBroken (render) raised ArgumentError: no such tag"], lines)
  end

  def test_an_error_of_the_root_component_names_it
    lines, raised = stderr_of { mount(CptBroken) }
    assert_equal("no such tag", raised ? raised.message : nil)
    assert_equal(["[Funicular] CptBroken (mount) raised ArgumentError: no such tag"], lines)
  end

  def test_an_error_of_an_update_names_the_component
    define_broken_components
    component = mount(CptBrokenLater)
    lines, raised = stderr_of { component.patch(broken: true) }
    assert_equal("broken on update", raised ? raised.message : nil)
    assert_equal(["[Funicular] CptBrokenLater (update) raised RuntimeError: broken on update"], lines)
  end

  # --- the error page of the router -------------------------------------

  def define_error_page_components
    define_broken_components
    return if Object.const_defined?(:CptGoodPage)

    Object.const_set(:CptGoodPage, Class.new(Funicular::Component))
    CptGoodPage.class_eval do
      def render
        div(id: "good") { "good" }
      end
    end

    # Raises while $cpt_break is true.
    Object.const_set(:CptFlakyPage, Class.new(Funicular::Component))
    CptFlakyPage.class_eval do
      def render
        raise "flaky" if $cpt_break
        div(id: "flaky") { "works" }
      end
    end

    Object.const_set(:CptMyErrorPage, Class.new(Funicular::Component))
    CptMyErrorPage.class_eval do
      def render
        div(id: "my-error") { "#{props[:error].message} at #{props[:location]} in #{props[:place]}" }
      end
    end

    Object.const_set(:CptBrokenShell, Class.new(Funicular::Component))
    CptBrokenShell.class_eval do
      def render
        raise "broken layout"
      end
    end
  end

  def body_text
    JS.global.eval("document.body.textContent").to_s
  end

  # A router on the fake DOM, in +env+. The block gets it with the
  # standard error turned away.
  def with_error_router(env = "development")
    router = query_router
    define_error_page_components
    Funicular.env = env
    stderr_of { yield router }
  ensure
    Funicular.env = nil
  end

  def test_a_page_that_raises_leaves_the_layout_and_shows_the_error
    _lines, raised = with_error_router do |router|
      router.layout(CptShell) do
        router.get("/broken", to: CptBroken)
        router.get("/good", to: CptGoodPage)
      end
      router.navigate("/broken")
      assert_equal("shell", text_of("shell"))
      assert_equal("no such tag", router.page_error.message)
      text = body_text
      assert_equal(true, text.include?("ArgumentError in CptBroken (render)"))
      assert_equal(true, text.include?("no such tag"))
      assert_equal(true, text.include?("Page: /broken"))
      assert_equal(true, text.include?("Retry"))

      # Another page takes the place of the error page.
      router.navigate("/good")
      assert_equal(nil, router.page_error)
      assert_equal("shell", text_of("shell"))
      assert_equal("good", text_of("good"))
      assert_equal(false, body_text.include?("no such tag"))
    end
    assert_equal(nil, raised)
  end

  def test_the_error_page_of_a_page_without_a_layout
    _lines, raised = with_error_router do |router|
      router.get("/broken", to: CptBroken)
      router.navigate("/broken")
      text = body_text
      assert_equal(true, text.include?("ArgumentError in CptBroken (mount)"))
      assert_equal(true, text.include?("Page: /broken"))
    end
    assert_equal(nil, raised)
  end

  def test_the_error_page_keeps_the_message_out_of_the_page_in_production
    lines, raised = with_error_router("production") do |router|
      router.layout(CptShell) do
        router.get("/broken", to: CptBroken)
      end
      router.navigate("/broken")
      text = body_text
      assert_equal(true, text.include?("Something went wrong."))
      assert_equal(true, text.include?("Reload"))
      assert_equal(false, text.include?("no such tag"))
      assert_equal(false, text.include?("CptBroken"))
    end
    assert_equal(nil, raised)
    # The console has it in every environment.
    assert_equal(["[Funicular] CptBroken (render) raised ArgumentError: no such tag"], lines)
  end

  def test_an_error_page_of_the_application_and_retry
    _lines, raised = with_error_router do |router|
      router.error_page(CptMyErrorPage)
      router.layout(CptShell) do
        router.get("/flaky", to: CptFlakyPage)
      end
      $cpt_break = true
      router.navigate("/flaky?x=1")
      assert_equal("flaky at /flaky?x=1 in CptFlakyPage (render)", text_of("my-error"))

      $cpt_break = false
      router.retry_page
      assert_equal(nil, router.page_error)
      assert_equal("works", text_of("flaky"))
      assert_equal("shell", text_of("shell"))
    end
    assert_equal(nil, raised)
  ensure
    $cpt_break = false
  end

  def test_a_query_change_on_the_error_page_tries_the_page_again
    _lines, raised = with_error_router do |router|
      router.get("/flaky", to: CptFlakyPage)
      $cpt_break = true
      router.navigate("/flaky?x=1")
      assert_equal("flaky", router.page_error.message)

      $cpt_break = false
      router.navigate("/flaky?x=2")
      assert_equal(nil, router.page_error)
      assert_equal("works", text_of("flaky"))
    end
    assert_equal(nil, raised)
  ensure
    $cpt_break = false
  end

  def test_a_layout_that_raises_goes_on_to_the_caller
    _lines, raised = with_error_router do |router|
      router.layout(CptBrokenShell) do
        router.get("/good", to: CptGoodPage)
      end
      router.navigate("/good")
    end
    assert_equal("broken layout", raised ? raised.message : nil)
  end

  # --- an exception below the page after its mount ------------------------

  def define_later_components
    return if Object.const_defined?(:CptLaterPage)

    Object.const_set(:CptLaterChild, Class.new(Funicular::Component))
    CptLaterChild.class_eval do
      def render
        raise "later broken" if props[:broken]
        span(id: "later-child") { "child" }
      end
    end

    # The child raises when the state of the page says so.
    Object.const_set(:CptLaterPage, Class.new(Funicular::Component))
    CptLaterPage.class_eval do
      def initialize_state
        { broken: false }
      end

      def render
        div(id: "later") { component(CptLaterChild, broken: state[:broken]) }
      end
    end

    Object.const_set(:CptGuardedLaterPage, Class.new(Funicular::Component))
    CptGuardedLaterPage.class_eval do
      def initialize_state
        { broken: false }
      end

      def render
        div(id: "guarded") do
          component(Funicular::ErrorBoundary,
                    fallback: ->(h, _error) { h.span(id: "fallback") { "fallback" } }) do
            component(CptLaterChild, broken: state[:broken])
          end
        end
      end
    end

    # The exception comes up in the mount itself.
    Object.const_set(:CptEarlyPage, Class.new(Funicular::Component))
    CptEarlyPage.class_eval do
      def initialize_state
        { broken: false }
      end

      def component_mounted
        patch(broken: true)
      end

      def render
        div(id: "early") { component(CptLaterChild, broken: state[:broken]) }
      end
    end
  end

  def test_a_patch_after_the_mount_shows_the_error_page_under_the_layout
    define_later_components
    lines, raised = with_error_router do |router|
      router.layout(CptShell) do
        router.get("/later", to: CptLaterPage)
        router.get("/good", to: CptGoodPage)
      end
      router.navigate("/later")
      assert_equal("child", text_of("later-child"))

      # A patch from an event handler or a callback, after the mount.
      router.current_component.patch(broken: true)
      assert_equal("later broken", router.page_error.message)
      assert_equal("shell", text_of("shell"))
      text = body_text
      assert_equal(true, text.include?("RuntimeError in CptLaterChild (render)"))
      assert_equal(true, text.include?("Page: /later"))

      # The next page takes the place of the error page, and a patch
      # after its mount goes to the error page as well.
      router.navigate("/good")
      assert_equal(nil, router.page_error)
      router.navigate("/later")
      router.current_component.patch(broken: true)
      assert_equal("later broken", router.page_error.message)
    end
    assert_equal(nil, raised)
    assert_equal(["[Funicular] CptLaterChild (render) raised RuntimeError: later broken",
                  "[Funicular] CptLaterChild (render) raised RuntimeError: later broken"], lines)
  end

  def test_a_patch_after_the_mount_shows_the_error_page_of_a_bare_page
    define_later_components
    lines, raised = with_error_router do |router|
      router.get("/later", to: CptLaterPage)
      router.navigate("/later")
      page = router.current_component
      page.patch(broken: true)
      assert_equal("later broken", router.page_error.message)
      assert_equal(false, page.mounted)
      assert_equal(true, body_text.include?("RuntimeError in CptLaterChild (render)"))
    end
    assert_equal(nil, raised)
    assert_equal(["[Funicular] CptLaterChild (render) raised RuntimeError: later broken"], lines)
  end

  def test_an_error_boundary_in_the_page_takes_the_exception_first
    define_later_components
    lines, raised = with_error_router do |router|
      router.layout(CptShell) do
        router.get("/guarded", to: CptGuardedLaterPage)
      end
      router.navigate("/guarded")
      router.current_component.patch(broken: true)
      assert_equal(nil, router.page_error)
      assert_equal("fallback", text_of("fallback"))
      assert_equal("shell", text_of("shell"))
    end
    assert_equal(nil, raised)
    assert_equal(["[Funicular] CptLaterChild (render) raised RuntimeError: later broken"], lines)
  end

  def test_a_layout_that_raises_after_its_mount_shows_the_error_page
    define_later_components
    unless Object.const_defined?(:CptToggleShell)
      Object.const_set(:CptToggleShell, Class.new(Funicular::Component))
      CptToggleShell.class_eval do
        def initialize_state
          { broken: false }
        end

        def render
          raise "shell broken" if state[:broken]
          div do
            h1(id: "shell") { "shell" }
            outlet
          end
        end
      end
    end
    lines, raised = with_error_router do |router|
      router.layout(CptToggleShell) do
        router.get("/later", to: CptLaterPage)
      end
      router.navigate("/later")
      router.instance_variable_get(:@layout_root).patch(broken: true)
      assert_equal("shell broken", router.page_error.message)
      # The layouts mount again, with the error page in the place of the page.
      assert_equal("shell", text_of("shell"))
      assert_equal(true, body_text.include?("RuntimeError in CptToggleShell (update)"))
    end
    assert_equal(nil, raised)
    assert_equal(["[Funicular] CptToggleShell (update) raised RuntimeError: shell broken"], lines)
  end

  # A preserved child renders again with the new props of its parent in
  # the diff, not in a mount of its own.
  def define_preserved_components
    define_later_components
    return if Object.const_defined?(:CptPreservedPage)

    Object.const_set(:CptPreservedPage, Class.new(Funicular::Component))
    CptPreservedPage.class_eval do
      def initialize_state
        { broken: false }
      end

      def render
        div(id: "preserved") do
          component(CptLaterChild, key: "c", preserve: true, broken: state[:broken])
        end
      end
    end

    Object.const_set(:CptGuardedPreservedPage, Class.new(Funicular::Component))
    CptGuardedPreservedPage.class_eval do
      def initialize_state
        { broken: false }
      end

      def render
        div(id: "guarded-preserved") do
          h1(id: "page-title") { "page" }
          component(Funicular::ErrorBoundary, key: "b", preserve: true,
                    fallback: ->(h, _error) { h.span(id: "fallback") { "fallback" } }) do
            component(CptLaterChild, key: "c", preserve: true, broken: state[:broken])
          end
        end
      end
    end
  end

  def test_a_preserved_child_that_raises_is_named_on_the_error_page
    define_preserved_components
    lines, raised = with_error_router do |router|
      router.get("/preserved", to: CptPreservedPage)
      router.navigate("/preserved")
      assert_equal("child", text_of("later-child"))
      router.current_component.patch(broken: true)
      assert_equal("later broken", router.page_error.message)
      assert_equal(true, body_text.include?("RuntimeError in CptLaterChild (render)"))
    end
    assert_equal(nil, raised)
    assert_equal(["[Funicular] CptLaterChild (render) raised RuntimeError: later broken"], lines)
  end

  def test_a_preserved_boundary_takes_the_exception_of_a_preserved_child
    define_preserved_components
    lines, raised = with_error_router do |router|
      router.get("/guarded-preserved", to: CptGuardedPreservedPage)
      router.navigate("/guarded-preserved")
      router.current_component.patch(broken: true)
      assert_equal(nil, router.page_error)
      assert_equal("fallback", text_of("fallback"))
      assert_equal("page", text_of("page-title"))
    end
    assert_equal(nil, raised)
    assert_equal(["[Funicular] CptLaterChild (render) raised RuntimeError: later broken"], lines)
  end

  # The router mounts the page: its own rescue takes the exception, as
  # before (the boundary of the page is off then).
  def test_an_exception_in_the_mount_goes_the_way_of_the_mount
    define_later_components
    lines, raised = with_error_router do |router|
      router.layout(CptShell) do
        router.get("/early", to: CptEarlyPage)
      end
      router.navigate("/early")
      assert_equal("later broken", router.page_error.message)
      assert_equal("shell", text_of("shell"))
    end
    assert_equal(nil, raised)
    assert_equal(["[Funicular] CptLaterChild (render) raised RuntimeError: later broken"], lines)
  end

  # --- a path that no route matches ---------------------------------------

  def define_not_found_components
    return if Object.const_defined?(:CptMyNotFound)

    Object.const_set(:CptMyNotFound, Class.new(Funicular::Component))
    CptMyNotFound.class_eval do
      def render
        div(id: "my-not-found") { "nothing at #{props[:location]}" }
      end
    end
  end

  def test_a_path_with_no_route_shows_the_not_found_page
    lines, raised = with_error_router do |router|
      router.get("/good", to: CptGoodPage)
      router.navigate("/nope?x=1")
      text = body_text
      assert_equal(true, text.include?("No route matches /nope?x=1"))
      # The routes of the router, for a path that is not spelled right.
      assert_equal(true, text.include?("/good  CptGoodPage"))
      assert_equal("/nope", router.current_path)
    end
    assert_equal(nil, raised)
    assert_equal(["[Funicular] No route matches /nope"], lines)
  end

  def test_the_not_found_page_shows_no_path_in_production
    lines, raised = with_error_router("production") do |router|
      router.get("/good", to: CptGoodPage)
      router.navigate("/nope")
      text = body_text
      assert_equal(true, text.include?("Page not found."))
      assert_equal(false, text.include?("/nope"))
      assert_equal(false, text.include?("CptGoodPage"))
    end
    assert_equal(nil, raised)
    # The console has it in every environment.
    assert_equal(["[Funicular] No route matches /nope"], lines)
  end

  def test_a_navigation_to_a_path_with_no_route_takes_the_page_away
    lines, raised = with_error_router do |router|
      router.layout(CptShell) do
        router.get("/good", to: CptGoodPage)
      end
      router.navigate("/good")
      assert_equal("good", text_of("good"))

      # The page before does not stay under the new URL.
      router.navigate("/nope")
      text = body_text
      assert_equal(false, text.include?("good\n"))
      assert_equal(nil, JS.global.eval("document.getElementById('good')"))
      assert_equal(true, text.include?("No route matches /nope"))
      # The default page has no layout.
      assert_equal(nil, JS.global.eval("document.getElementById('shell')"))

      # The same path again: no second report, the page stays.
      router.navigate("/nope")
      # Another path with no route: its own report.
      router.navigate("/nope2")
      assert_equal(true, body_text.include?("No route matches /nope2"))

      router.navigate("/good")
      assert_equal("shell", text_of("shell"))
      assert_equal("good", text_of("good"))
      assert_equal(false, body_text.include?("No route matches"))
    end
    assert_equal(nil, raised)
    assert_equal(["[Funicular] No route matches /nope", "[Funicular] No route matches /nope2"], lines)
  end

  def test_a_not_found_page_of_the_application_under_its_layout
    _lines, raised = with_error_router do |router|
      define_not_found_components
      router.layout(CptShell) do
        router.get("/good", to: CptGoodPage)
        router.not_found(CptMyNotFound)
      end
      router.navigate("/good")
      root = router.instance_variable_get(:@layout_root)
      router.navigate("/nope?x=1")
      assert_equal("shell", text_of("shell"))
      assert_equal("nothing at /nope?x=1", text_of("my-not-found"))
      # The layout of the page before is the one of the call: it stays.
      assert_equal(true, root.equal?(router.instance_variable_get(:@layout_root)))

      router.navigate("/good")
      assert_equal("good", text_of("good"))
      assert_equal(nil, JS.global.eval("document.getElementById('my-not-found')"))
    end
    assert_equal(nil, raised)
  end

  def test_a_not_found_page_of_the_application_without_a_layout
    _lines, raised = with_error_router do |router|
      define_not_found_components
      router.layout(CptShell) do
        router.get("/good", to: CptGoodPage)
      end
      router.not_found(CptMyNotFound)
      router.navigate("/nope")
      assert_equal("nothing at /nope", text_of("my-not-found"))
      assert_equal(nil, JS.global.eval("document.getElementById('shell')"))
    end
    assert_equal(nil, raised)
  end

  def test_the_default_fallback_of_an_error_boundary_in_production
    define_error_page_components
    Object.const_set(:CptGuarded, Class.new(Funicular::Component)) unless Object.const_defined?(:CptGuarded)
    CptGuarded.class_eval do
      def render
        component(Funicular::ErrorBoundary) { component(CptBroken) }
      end
    end
    Funicular.env = "production"
    stderr_of { mount(CptGuarded) }
    text = body_text
    assert_equal(true, text.include?("Something went wrong"))
    assert_equal(false, text.include?("no such tag"))
  ensure
    Funicular.env = nil
  end

  # --- what an ErrorBoundary takes after its first render ----------------

  def define_boundary_components
    define_error_page_components
    return if Object.const_defined?(:EbInner)

    # Renders from its own state: a patch of this component is a render
    # of neither its parent nor the boundary.
    Object.const_set(:EbInner, Class.new(Funicular::Component))
    EbInner.class_eval do
      def initialize_state
        { mode: "ok" }
      end

      def component_mounted
        $eb_log << :inner_mounted
      end

      def component_updated
        raise "updated broken" if state[:mode] == "updated"
      end

      def render
        raise "inner broken" if state[:mode] == "raise"
        div do
          span(id: "eb-inner") { "inner #{state[:mode]}" }
          component(CptBroken) if state[:mode] == "grandchild"
          component(EbMountBroken) if state[:mode] == "mounted"
        end
      end
    end

    Object.const_set(:EbMountBroken, Class.new(Funicular::Component))
    EbMountBroken.class_eval do
      def component_mounted
        raise "mounted broken"
      end

      def render
        div(id: "eb-mount-broken") { "mount child" }
      end
    end

    # A boundary around two components. on_error keeps what it gets.
    Object.const_set(:EbHolder, Class.new(Funicular::Component))
    EbHolder.class_eval do
      def render
        div do
          h1(id: "eb-top") { "top" }
          component(Funicular::ErrorBoundary, on_error: ->(error, info) { $eb_log << [error.message, info[:component_class]] }) do
            div do
              component(EbMountBroken) if props[:first_broken]
              component(EbInner)
            end
          end
        end
      end
    end
  end

  # The EbInner of a mounted EbHolder.
  def inner_of(holder)
    found = [] #: Array[Funicular::Component]
    holder.send(:collect_child_components_recursive, holder.vdom, found)
    found.find { |c| c.is_a?(EbInner) }
  end

  def boundary_of(holder)
    found = [] #: Array[Funicular::Component]
    holder.send(:collect_child_components_recursive, holder.vdom, found)
    found.find { |c| c.is_a?(Funicular::ErrorBoundary) }
  end

  def with_boundary(props = {})
    define_boundary_components
    $eb_log = []
    Funicular.env = "development"
    holder = nil
    lines, raised = stderr_of { holder = mount(EbHolder, props) }
    result = stderr_of { yield holder } if block_given?
    [holder, lines, raised, result]
  ensure
    Funicular.env = nil
  end

  def element?(id)
    JS.global.eval("document.getElementById('#{id}') ? 1 : 0").to_i == 1
  end

  def test_a_boundary_takes_the_render_of_a_patch_below_it
    _holder, _, _, result = with_boundary do |holder|
      inner_of(holder).patch(mode: "raise")
    end
    lines, raised = result
    # The caller of patch goes on.
    assert_equal(nil, raised)
    assert_equal(["[Funicular] EbInner (update) raised RuntimeError: inner broken"], lines)
    assert_equal("top", text_of("eb-top"))
    assert_equal(false, element?("eb-inner"))
    text = body_text
    assert_equal(true, text.include?("Something went wrong"))
    assert_equal(true, text.include?("RuntimeError: inner broken"))
    assert_equal(true, $eb_log.include?(["inner broken", "EbInner"]))
  end

  def test_a_boundary_takes_a_new_component_of_a_patch_below_it
    _holder, _, _, result = with_boundary do |holder|
      inner_of(holder).patch(mode: "grandchild")
    end
    lines, raised = result
    assert_equal(nil, raised)
    assert_equal(["[Funicular] CptBroken (render) raised ArgumentError: no such tag"], lines)
    # Nothing of the render that stopped in the middle stays.
    assert_equal(false, element?("eb-inner"))
    assert_equal(false, body_text.include?("inner grandchild"))
    assert_equal(true, body_text.include?("ArgumentError: no such tag"))
  end

  def test_a_boundary_takes_component_mounted_of_a_new_component
    _holder, _, _, result = with_boundary do |holder|
      inner_of(holder).patch(mode: "mounted")
    end
    lines, raised = result
    assert_equal(nil, raised)
    assert_equal(["[Funicular] EbMountBroken (mount) raised RuntimeError: mounted broken"], lines)
    assert_equal(false, element?("eb-mount-broken"))
    assert_equal(true, body_text.include?("RuntimeError: mounted broken"))
  end

  def test_a_boundary_takes_component_updated
    _holder, _, _, result = with_boundary do |holder|
      inner_of(holder).patch(mode: "updated")
    end
    lines, raised = result
    assert_equal(nil, raised)
    assert_equal(["[Funicular] EbInner (update) raised RuntimeError: updated broken"], lines)
    assert_equal(false, element?("eb-inner"))
    assert_equal(true, body_text.include?("RuntimeError: updated broken"))
  end

  def test_a_boundary_takes_component_mounted_of_the_first_mount
    _holder, lines, raised, = with_boundary(first_broken: true)
    assert_equal(nil, raised)
    assert_equal(["[Funicular] EbMountBroken (mount) raised RuntimeError: mounted broken"], lines)
    assert_equal("top", text_of("eb-top"))
    assert_equal(false, element?("eb-mount-broken"))
    assert_equal(true, body_text.include?("RuntimeError: mounted broken"))
    # The component after it in the boundary left with the subtree: its
    # component_mounted does not run.
    assert_equal(false, $eb_log.include?(:inner_mounted))
    assert_equal(false, element?("eb-inner"))
  end

  def test_the_console_has_an_exception_that_a_boundary_took_in_its_first_render
    define_boundary_components
    unless Object.const_defined?(:CptGuardedDev)
      Object.const_set(:CptGuardedDev, Class.new(Funicular::Component))
      CptGuardedDev.class_eval do
        def render
          component(Funicular::ErrorBoundary) { component(CptBroken) }
        end
      end
    end
    lines, raised = stderr_of { mount(CptGuardedDev) }
    assert_equal(nil, raised)
    assert_equal(["[Funicular] CptBroken (render) raised ArgumentError: no such tag"], lines)
  end

  def test_reset_shows_the_children_again_after_a_patch_below_failed
    holder, = with_boundary do |h|
      inner_of(h).patch(mode: "raise")
    end
    boundary = boundary_of(holder)
    _lines, raised = stderr_of { boundary.reset }
    assert_equal(nil, raised)
    assert_equal("inner ok", text_of("eb-inner"))
    assert_equal(false, body_text.include?("Something went wrong"))
  end

  # A component in an element that leaves the tree unmounts, as one that
  # leaves by itself does.
  def test_a_component_in_an_element_that_leaves_unmounts
    $cpt_log = []
    unless Object.const_defined?(:EbWrapped)
      Object.const_set(:EbLeaf, Class.new(Funicular::Component))
      EbLeaf.class_eval do
        def component_unmounted
          $cpt_log << :leaf_unmounted
        end

        def render
          span(id: "eb-leaf") { "leaf" }
        end
      end
      Object.const_set(:EbWrapped, Class.new(Funicular::Component))
      EbWrapped.class_eval do
        def initialize_state
          { show: true }
        end

        def render
          div do
            if state[:show]
              div(id: "eb-wrap") { component(EbLeaf) }
            else
              p { "gone" }
            end
          end
        end
      end
    end
    component = mount(EbWrapped)
    assert_equal("leaf", text_of("eb-leaf"))
    component.patch(show: false)
    assert_equal(false, element?("eb-leaf"))
    assert_equal([:leaf_unmounted], $cpt_log)
  end

  # --- an ErrorBoundary after a hydrate, and in the HTML of the server ---

  def define_hy
    return if Object.const_defined?(:HyChild)
    Object.const_set(:HyChild, Class.new(Funicular::Component))
    HyChild.class_eval do
      def initialize_state
        { broken: false }
      end

      def render
        raise "hy render broken" if $hy_mode == :render
        raise "hy patch broken" if state[:broken]
        span(id: "hy-child") { "hy child" }
      end
    end
    Object.const_set(:HyPage, Class.new(Funicular::Component))
    HyPage.class_eval do
      def render
        div do
          h1(id: "hy-top") { "hy top" }
          component(Funicular::ErrorBoundary) { component(HyChild) }
        end
      end
    end
  end

  # A DOM as the server sends it: the page mounted with nothing broken.
  def hy_server_dom
    define_hy
    $hy_mode = nil
    Funicular.env = "development"
    mount(HyPage)
    JS.global.eval("document.body.childNodes[0]")
  end

  def test_a_boundary_takes_a_patch_below_it_after_a_hydrate
    dom = hy_server_dom
    page = HyPage.new
    lines, raised = stderr_of { page.hydrate(dom) }
    assert_equal(nil, raised)
    assert_equal([], lines)
    child = inner_child_of(page)
    lines, raised = stderr_of { child.patch(broken: true) }
    assert_equal(nil, raised)
    assert_equal(["[Funicular] HyChild (update) raised RuntimeError: hy patch broken"], lines)
    # The whole fallback is there, its first element too.
    assert_equal("hy topSomething went wrongRuntimeError: hy patch brokenComponent: HyChild", body_text)
  ensure
    Funicular.env = nil
  end

  def inner_child_of(page)
    found = [] #: Array[Funicular::Component]
    page.send(:collect_child_components_recursive, page.vdom, found)
    found.find { |c| c.is_a?(HyChild) }
  end

  # A hydrate does not hand an exception to a boundary: it raises, and
  # the router then mounts the page, where the boundary takes it.
  def test_a_hydrate_raises_for_an_exception_below_a_boundary
    dom = hy_server_dom
    $hy_mode = :render
    page = HyPage.new
    lines, raised = stderr_of { page.hydrate(dom) }
    assert_equal("hy render broken", raised ? raised.message : nil)
    assert_equal(["[Funicular] HyChild (hydrate) raised RuntimeError: hy render broken"], lines)
  ensure
    $hy_mode = nil
    Funicular.env = nil
  end

  def test_the_html_of_the_server_has_the_fallback_of_a_boundary
    define_hy
    $hy_mode = :render
    Funicular.env = "development"
    html = ""
    lines, raised = stderr_of { html = Funicular::VDOM::HTMLSerializer.serialize(HyPage.new.build_vdom) }
    assert_equal(nil, raised)
    assert_equal(["[Funicular] HyChild (render) raised RuntimeError: hy render broken"], lines)
    assert_equal(true, html.include?('<h1 id="hy-top">hy top</h1>'))
    assert_equal(true, html.include?("Something went wrong"))
    assert_equal(true, html.include?("RuntimeError: hy render broken"))
    assert_equal(false, html.include?("hy child"))
  ensure
    $hy_mode = nil
    Funicular.env = nil
  end

  # A component that a hydrate made leaves as one that a mount made: the
  # patch puts the new node in its place.
  def test_a_patch_replaces_a_hydrated_child
    unless Object.const_defined?(:HySwapLeaf)
      Object.const_set(:HySwapLeaf, Class.new(Funicular::Component))
      HySwapLeaf.class_eval do
        def render
          span(id: "hy-leaf") { "leaf" }
        end
      end
      Object.const_set(:HySwap, Class.new(Funicular::Component))
      HySwap.class_eval do
        def initialize_state
          { show: true }
        end

        def render
          div do
            if state[:show]
              component(HySwapLeaf)
            else
              p(id: "hy-gone") { "gone" }
            end
          end
        end
      end
    end
    mount(HySwap)
    page = HySwap.new
    page.hydrate(JS.global.eval("document.body.childNodes[0]"))
    assert_equal("leaf", body_text)
    page.patch(show: false)
    assert_equal("gone", body_text)
    # The root of a hydrate has its container: an unmount takes it out.
    page.unmount
    assert_equal("", body_text)
  end

  def test_a_patch_below_no_boundary_raises_as_before
    define_boundary_components
    $eb_log = []
    inner = mount(EbInner)
    lines, raised = stderr_of { inner.patch(mode: "raise") }
    assert_equal("inner broken", raised ? raised.message : nil)
    assert_equal(["[Funicular] EbInner (update) raised RuntimeError: inner broken"], lines)
  end

  def test_an_exception_of_a_handler_is_one_line_and_the_page_stays
    unless Object.const_defined?(:CptRaisingButton)
      Object.const_set(:CptRaisingButton, Class.new(Funicular::Component))
      CptRaisingButton.class_eval do
        def initialize_state
          { clicks: 0 }
        end

        def render
          button(id: "raising", onclick: -> {
            patch(clicks: state[:clicks] + 1)
            raise "handler broken"
          }) { "clicks #{state[:clicks]}" }
        end
      end
    end
    component = mount(CptRaisingButton)
    lines, raised = stderr_of do
      click("raising")
      click("raising")
    end
    assert_equal(nil, raised)
    # The JS bridge writes no "Callback <id>: ..." line after it, and the
    # handler runs for the next click.
    assert_equal(["[Funicular] CptRaisingButton(proc) (onclick) raised RuntimeError: handler broken",
                  "[Funicular] CptRaisingButton(proc) (onclick) raised RuntimeError: handler broken"], lines)
    assert_equal("clicks 2", text_of("raising"))
    component.unmount
  end

  # The handler runs as a task of its own: give it time to end.
  def click(id)
    JS.global.eval("document.getElementById('#{id}').dispatchEvent(new Event('click'))")
    wait(20)
  end

  # In steps of 10 ms: the Node runner ends a run in which no task ran
  # for about 100 ms.
  def wait(ms)
    (ms / 10).times do
      JS.global.eval("new Promise((r) => setTimeout(r, 10))").await
    end
  end

  def text_of(id)
    JS.global.eval("document.getElementById('#{id}').textContent").to_s
  end

  # The elements with this id: 2 tells that a node was inserted twice.
  def count_of(id)
    JS.global.eval(<<~JS).to_i
      (function count(node) {
        let n = 0;
        for (const c of node.childNodes) {
          if (c.nodeType !== 1) continue;
          if (c.attributes.id === '#{id}') n += 1;
          n += count(c);
        }
        return n;
      })(document)
    JS
  end

  def updating(component)
    component.updating? ? true : false
  end

  # ---- a patch from another task ----

  def test_patch_from_another_task_renders_while_a_child_hook_is_suspended
    parent = mount(CptParent)
    Task.new(name: "cpt-owner") { parent.patch(show: true) }
    wait(20)
    # The owner task is inside patch, suspended in the child's hook. The
    # render is done, so the component is not updating.
    assert_equal([:child_mounted_begin], $cpt_log)
    assert_equal(false, updating(parent))

    parent.patch(note: "hello")
    # It does not wait for the hook: the DOM follows at once.
    assert_equal("hello", parent.state[:note])
    assert_equal("hello", text_of("echo"))

    wait(120)
    assert_equal([:child_mounted_begin, :child_mounted_end], $cpt_log)
    assert_equal(false, updating(parent))
    assert_equal("hello", text_of("echo"))
    assert_equal(1, count_of("child"))
  end

  def test_suspense_resolved_during_a_suspended_child_hook_renders_once
    parent = mount(CptSuspended)
    assert_equal("loading", text_of("data"))
    Task.new(name: "cpt-owner") { parent.patch(show: true) }
    wait(20)
    assert_equal([:child_mounted_begin], $cpt_log)

    # The resolve renders against the vdom of the DOM as it is now. A
    # vdom from before the child would insert the child a second time.
    $cpt_resolve.call("data")
    assert_equal("loaded", text_of("data"))
    assert_equal(1, count_of("child"))

    wait(120)
    assert_equal([:child_mounted_begin, :child_mounted_end], $cpt_log)
    assert_equal(1, count_of("child"))
  end

  def test_child_removed_during_a_suspended_hook_gets_no_mounted_hook
    pair = mount(CptPair)
    Task.new(name: "cpt-owner") { pair.patch(show: true) }
    wait(20)
    assert_equal([:child_mounted_begin], $cpt_log)
    assert_equal(1, count_of("probe"))

    # Another task takes both children away before the probe's turn.
    pair.patch(show: false)
    assert_equal(0, count_of("probe"))

    wait(120)
    assert_equal([:child_mounted_begin, :child_mounted_end], $cpt_log)
    assert_equal(0, count_of("probe"))
    assert_equal(false, updating(pair))
  end

  def test_several_patches_during_one_update_all_reach_the_dom
    parent = mount(CptParent)
    Task.new(name: "cpt-owner") { parent.patch(show: true) }
    wait(20)
    parent.patch(note: "h")
    parent.patch(note: "he")
    parent.patch(note: "hel")
    assert_equal("hel", parent.state[:note])
    wait(120)
    assert_equal("hel", text_of("echo"))
  end

  # ---- the children of a patched component ----

  def test_child_with_a_lambda_prop_keeps_its_state
    owner = mount(CptOwner)
    click("inc")
    assert_equal("1", text_of("count"))

    # The lambda is a new object in each render. That alone does not
    # make a new child.
    owner.patch(n: 1)
    assert_equal("1", text_of("n"))
    assert_equal("1", text_of("count"))
    assert_equal([:counter_mounted], $cpt_log)

    # The child calls the lambda of the last render.
    click("pick")
    assert_equal([:counter_mounted, "picked:1"], $cpt_log)
  end

  def test_preserved_child_calls_the_lambda_of_the_last_render
    owner = mount(CptOwner, preserve: true)
    click("inc")
    owner.patch(n: 1)
    assert_equal("1", text_of("count"))
    click("pick")
    assert_equal([:counter_mounted, "picked:1"], $cpt_log)
  end

  def test_child_with_a_method_prop_is_not_rendered_again
    owner = mount(CptOwner, handler: :method)
    assert_equal(1, $cpt_renders)
    owner.patch(n: 1)
    # method(:pick) is equal in each render: nothing changed for the child.
    assert_equal(1, $cpt_renders)
    click("pick")
    assert_equal([:counter_mounted, "picked by method"], $cpt_log)
  end

  def test_child_without_preserve_is_replaced_when_a_data_prop_changes
    owner = mount(CptOwner)
    click("inc")
    assert_equal("1", text_of("count"))
    owner.patch(label: "b")
    assert_equal("b", text_of("label"))
    # A new instance: its state starts again.
    assert_equal("0", text_of("count"))
    assert_equal([:counter_mounted, :counter_mounted], $cpt_log)
  end

  def test_preserved_child_keeps_its_state_when_a_data_prop_changes
    owner = mount(CptOwner, preserve: true)
    click("inc")
    owner.patch(label: "b")
    assert_equal("b", text_of("label"))
    assert_equal("1", text_of("count"))
    assert_equal([:counter_mounted], $cpt_log)
  end

  # ---- a patch from the same task, inside the update ----

  # ---- a control in an element that has a handler ----

  def test_click_reaches_the_ancestor_without_stop_propagation
    define_row_components
    mount(CptRow)
    bubble_click("plain")
    assert_equal([:plain, :row], $cpt_log.sort_by { |e| e.to_s })
  end

  def test_stop_propagation_keeps_the_click_from_the_ancestor
    define_row_components
    mount(CptRow)
    bubble_click("stop")
    assert_equal([:stop], $cpt_log)
    # The prop is not an HTML attribute.
    assert_equal("", JS.global.eval("String(document.getElementById('stop').getAttribute('stop_propagation') || '')").to_s)
  end

  def test_stop_propagation_takes_event_names
    define_row_components
    mount(CptRow)
    bubble_click("stop-click")
    assert_equal([:stop_click], $cpt_log)

    $cpt_log = []
    bubble_click("stop-other")
    assert_equal([:row, :stop_other], $cpt_log.sort_by { |e| e.to_s })
  end

  def test_stop_propagation_follows_the_last_render
    define_row_components
    component = mount(CptRow)
    bubble_click("toggle")
    # Wait for the end of the render. A render takes off every handler and
    # binds them again, and other tasks run in between: a click that
    # arrives in that time finds no handler.
    20.times do
      break if component.state[:stop] == false && !component.updating?
      wait(10)
    end
    wait(30)
    assert_equal([], $cpt_log)
    bubble_click("stop")
    assert_equal([:row, :stop], $cpt_log.sort_by { |e| e.to_s })
  end

  def test_link_to_stops_the_click_and_calls_its_onclick_first
    define_row_components
    mount(CptRow)
    bubble_click("link")
    assert_equal([[:link, "click"], [:navigate, "/next"]], $cpt_log)
  end

  def test_link_to_lets_the_click_through_on_request
    define_row_components
    mount(CptRow)
    bubble_click("open-link")
    assert_equal([[:navigate, "/next"], :row], $cpt_log.sort_by { |e| e.to_s })
  end

  def test_button_to_stops_the_click_and_calls_its_onclick_first
    define_row_components
    mount(CptRow)
    bubble_click("button-to")
    assert_equal([:button_to, [:request, :post, "/rows/1"]], $cpt_log)
  end

  # Both events are in their queues when the first handler unmounts the
  # component. Whatever the order of the two tasks, a handler never runs
  # on the component after the unmount.
  def test_handler_of_an_unmounted_component_does_not_run
    define_row_components
    component = mount(CptLeaving)
    bubble_click("leave")
    assert_equal(false, component.instance_variable_get(:@mounted) ? true : false)
    after_leave = $cpt_log.drop_while { |e| e != :leave }
    assert_equal([:leave], after_leave)
  end

  # ---- SVG ----

  def test_mount_makes_svg_elements_in_the_svg_namespace
    mount(CptChart)
    assert_equal(HTML_NAMESPACE, namespace_of("chart"))
    assert_equal(SVG_NAMESPACE, namespace_of("svg"))
    assert_equal(SVG_NAMESPACE, namespace_of("rect-0"))
    assert_equal(SVG_NAMESPACE, namespace_of("foreign"))
    assert_equal(SVG_NAMESPACE, namespace_of("swap"))
    assert_equal("0 0 10 10", JS.global.eval("document.getElementById('svg').getAttribute('viewBox')").to_s)
    # The root of a child component and the element in it.
    assert_equal(SVG_NAMESPACE, namespace_of("bar-0"))
    assert_equal(SVG_NAMESPACE, namespace_of("bar-rect-0"))
    # HTML in a foreignObject, and the same tag name outside the svg.
    assert_equal(HTML_NAMESPACE, namespace_of("html-in-svg"))
    assert_equal(HTML_NAMESPACE, namespace_of("html-a"))
  end

  def test_update_makes_new_svg_elements_in_the_svg_namespace
    mount(CptChart)
    click("chart")
    assert_equal(1, count_of("rect-1"))
    assert_equal(SVG_NAMESPACE, namespace_of("rect-1"))
    assert_equal(SVG_NAMESPACE, namespace_of("bar-1"))
    assert_equal(SVG_NAMESPACE, namespace_of("bar-rect-1"))
    # A replaced element: <text> became the <a> of SVG.
    assert_equal("a", tag_name_of("swap"))
    assert_equal(SVG_NAMESPACE, namespace_of("swap"))
    assert_equal(HTML_NAMESPACE, namespace_of("html-in-svg"))
    assert_equal(HTML_NAMESPACE, namespace_of("html-a"))
  end

  def test_patch_from_a_child_hook_in_the_same_task_is_applied
    host = mount(CptHost)
    host.patch(show: true)
    # The hook runs after the render: the component is not updating.
    assert_equal([false], $cpt_log)
    assert_equal("yes", host.state[:ready])
    assert_equal("yes", text_of("ready"))
    assert_equal(false, updating(host))
  end

  def test_conditional_patch_in_component_updated_settles
    measured = mount(CptMeasured)
    measured.patch(text: "abcd")
    assert_equal(40, measured.state[:width])
    assert_equal("40", text_of("width"))
    # One update for the text, one for the width, and no third.
    assert_equal([:updated, :updated], $cpt_log)
    assert_equal(false, updating(measured))
  end

  def test_unconditional_patch_in_component_updated_raises
    runaway = mount(CptRunaway)
    message = nil
    begin
      runaway.patch(n: 1)
    rescue Funicular::UpdateLoopError => e
      message = e.message
    end
    assert_equal(true, !message.nil?)
    # The message names the component and the keys of the last patch.
    assert_equal(true, message.to_s.include?("CptRunaway"))
    assert_equal(true, message.to_s.include?("n"))
    # The component is left usable.
    assert_equal(false, updating(runaway))
  end

  # ---- component_updated takes the props and the state of before ----

  def define_previous_components
    return if Object.const_defined?(:CptPrevBoth)

    Object.const_set(:CptPrevBoth, Class.new(Funicular::Component))
    CptPrevBoth.class_eval do
      def initialize_state
        { n: 0 }
      end

      def component_updated(prev_props, prev_state)
        $cpt_log << [prev_props[:tab], props[:tab], prev_state[:n], state[:n]]
      end

      def render
        span(id: "n") { "#{props[:tab]}#{state[:n]}" }
      end
    end

    Object.const_set(:CptPrevProps, Class.new(Funicular::Component))
    CptPrevProps.class_eval do
      def component_updated(prev_props)
        $cpt_log << [prev_props[:tab], props[:tab]]
      end

      def render
        span(id: "tab") { props[:tab].to_s }
      end
    end

    # Its child stays (preserve: true) and renders with the new props.
    Object.const_set(:CptPrevParent, Class.new(Funicular::Component))
    CptPrevParent.class_eval do
      def initialize_state
        { tab: "a" }
      end

      def render
        div do
          component(CptPrevProps, tab: state[:tab], preserve: true)
        end
      end
    end
  end

  def test_component_updated_gets_the_state_of_the_render_before
    define_previous_components
    both = mount(CptPrevBoth, tab: "a")
    both.patch(n: 1)
    both.patch(n: 5)

    assert_equal([["a", "a", 0, 1], ["a", "a", 1, 5]], $cpt_log)
  end

  def test_component_updated_with_one_parameter_gets_the_props
    define_previous_components
    one = mount(CptPrevProps, tab: "a")
    one.props = { tab: "b" }
    one.patch({})

    assert_equal([["a", "b"]], $cpt_log)
  end

  def test_component_updated_of_a_kept_child_gets_its_props_of_before
    define_previous_components
    parent = mount(CptPrevParent)
    parent.patch(tab: "b")
    parent.patch(tab: "c")

    assert_equal("c", text_of("tab"))
    assert_equal([["a", "b"], ["b", "c"]], $cpt_log)
  end

  # ---- a navigation that changes only the query ----

  def define_query_components
    return if Object.const_defined?(:CptQueryPage)

    # A page that shows a prop from the query and keeps a count in its
    # state. $cpt_pages has every instance that was made.
    Object.const_set(:CptQueryPage, Class.new(Funicular::Component))
    CptQueryPage.class_eval do
      def initialize_state
        $cpt_pages << self
        { count: 0 }
      end

      def component_updated
        $cpt_log << [:updated, props[:open]]
      end

      def component_unmounted
        $cpt_log << :unmounted
      end

      def render
        div do
          span(id: "open") { props[:open].to_s }
          span(id: "id") { props[:id].to_s }
          span(id: "count") { state[:count].to_s }
        end
      end
    end

    Object.const_set(:CptShell, Class.new(Funicular::Component))
    CptShell.class_eval do
      def render
        div do
          h1(id: "shell") { "shell" }
          outlet
        end
      end
    end

    # A layout whose render is the outlet alone: the page is the root of
    # the render, not one of a list of children.
    Object.const_set(:CptBareShell, Class.new(Funicular::Component))
    CptBareShell.class_eval do
      def render
        outlet
      end
    end
  end

  # A router on the fake DOM. location and history are what the router
  # reads and writes in navigate.
  def query_router
    define_query_components
    $cpt_pages = []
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
    Funicular::Router.new(JS.global.eval("document.body"))
  end

  def check_query_navigation(router)
    router.navigate("/drawings?open=1")
    wait(20)
    page = $cpt_pages[0]
    assert_equal("1", text_of("open"))
    page.patch(count: 5)
    assert_equal("5", text_of("count"))
    $cpt_log.clear

    # Only the query changes: the same page, with its state.
    router.navigate("/drawings?open=2")
    wait(20)
    assert_equal(1, $cpt_pages.size)
    assert_equal("2", text_of("open"))
    assert_equal("5", text_of("count"))
    assert_equal("2", page.props[:open])
    assert_equal([[:updated, "2"]], $cpt_log)
    assert(page.equal?(router.current_component))

    # The query goes away.
    router.navigate("/drawings")
    wait(20)
    assert_equal(1, $cpt_pages.size)
    assert_equal("", text_of("open"))
    assert_equal("5", text_of("count"))

    # Another path, the same component class: a new page.
    $cpt_log.clear
    router.navigate("/drawings/7?open=3")
    wait(20)
    assert_equal(2, $cpt_pages.size)
    assert_equal("3", text_of("open"))
    assert_equal("7", text_of("id"))
    assert_equal("0", text_of("count"))
    assert_equal([:unmounted], $cpt_log)
    assert_equal(1, count_of("count"))
  end

  def test_query_only_navigation_keeps_a_page_without_a_layout
    router = query_router
    router.get("/drawings", to: CptQueryPage)
    router.get("/drawings/:id", to: CptQueryPage)
    check_query_navigation(router)
  end

  def test_query_only_navigation_keeps_a_page_under_a_layout
    router = query_router
    router.layout(CptShell) do
      router.get("/drawings", to: CptQueryPage)
      router.get("/drawings/:id", to: CptQueryPage)
    end
    check_query_navigation(router)
    assert_equal("shell", text_of("shell"))
  end

  def test_query_only_navigation_keeps_a_page_that_is_the_root_of_a_layout
    router = query_router
    router.layout(CptBareShell) do
      router.get("/drawings", to: CptQueryPage)
      router.get("/drawings/:id", to: CptQueryPage)
    end
    check_query_navigation(router)
  end

  def test_query_only_navigation_reaches_a_page_under_two_layouts
    router = query_router
    router.layout(CptShell) do
      router.layout(CptBareShell) do
        router.get("/drawings", to: CptQueryPage)
        router.get("/drawings/:id", to: CptQueryPage)
      end
    end
    check_query_navigation(router)
  end
end
