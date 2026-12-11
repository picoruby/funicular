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
        constructor(doc, tag) {
          super(doc);
          this.nodeType = 1;
          this.tagName = String(tag).toUpperCase();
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
        createTextNode(text) { return new FakeText(this, text); }
        getElementById(id) { return this._find(id); }
      };
      globalThis.document = new Document();
    })();
  FUNICULAR_FAKE_DOM

  def setup
    JS.global.eval(FAKE_DOM)
    define_components
    $cpt_log = []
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
        patch(ready: "yes")
      end

      def render
        div do
          span(id: "ready") { state[:ready] }
          component(CptEagerChild, on_ready: method(:ready)) if state[:show]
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
  end

  def mount(component_class)
    component = component_class.new
    component.mount(JS.global.eval("document.body"))
    component
  end

  def wait(ms)
    JS.global.eval("new Promise((r) => setTimeout(r, #{ms}))").await
  end

  def text_of(id)
    JS.global.eval("document.getElementById('#{id}').textContent").to_s
  end

  def updating(component)
    component.updating? ? true : false
  end

  # ---- a patch from another task ----

  def test_patch_from_another_task_during_a_suspended_update_is_kept
    parent = mount(CptParent)
    Task.new(name: "cpt-owner") { parent.patch(show: true) }
    wait(20)
    # The owner task is inside patch, suspended in the child's hook.
    assert_equal([:child_mounted_begin], $cpt_log)
    assert_equal(true, updating(parent))

    parent.patch(note: "hello")
    # The state is merged at once, so a handler that reads it sees it.
    assert_equal("hello", parent.state[:note])

    wait(120)
    # The render follows when the update ends.
    assert_equal([:child_mounted_begin, :child_mounted_end], $cpt_log)
    assert_equal(false, updating(parent))
    assert_equal("hello", parent.state[:note])
    assert_equal("hello", text_of("echo"))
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

  # ---- a patch from the same task, inside the update ----

  def test_patch_from_a_child_hook_in_the_same_task_is_applied
    host = mount(CptHost)
    host.patch(show: true)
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
end
