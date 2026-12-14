# frozen_string_literal: true

require "test_helper"

# Exercises the SSR half of Funicular under CRuby: the shared HTMLSerializer
# and the full path of loading the mrblib runtime + a fixture app, then
# rendering a routed component to HTML with injected state.
class SSRTest < Minitest::Test
  APP_DIR = File.expand_path("fixtures/funicular_app", __dir__)

  def setup
    Funicular::SSR::Runtime.load_framework!
  end

  # --- HTMLSerializer (pure Ruby) ---------------------------------------

  def serialize(vnode)
    Funicular::VDOM::HTMLSerializer.serialize(vnode)
  end

  def el(tag, props = {}, children = [])
    Funicular::VDOM::Element.new(tag, props, children)
  end

  def test_serializes_element_with_attributes
    assert_equal '<div class="box" id="x"></div>',
                 serialize(el("div", { class: "box", id: "x" }))
  end

  def test_escapes_text_content
    assert_equal "<p>a &amp; b &lt;c&gt;</p>",
                 serialize(el("p", {}, ["a & b <c>"]))
  end

  def test_marks_empty_slots_and_seams_between_texts
    assert_equal "<div><!----><b></b>a<!---->b<i></i>c</div>",
                 serialize(el("div", {}, [nil, el("b"), "a", "b", el("i"), "c"]))
  end

  def test_raw_text_elements_are_not_marked
    assert_equal "<textarea>ab</textarea>", serialize(el("textarea", {}, [nil, "a", "b"]))
  end

  def test_doubles_the_leading_newline_the_parser_strips
    assert_equal "<pre>\n\nfoo</pre>", serialize(el("pre", {}, ["\nfoo"]))
    assert_equal "<textarea>\n\nfoo</textarea>", serialize(el("textarea", {}, ["\nfoo"]))
    assert_equal "<pre>foo\n</pre>", serialize(el("pre", {}, ["foo\n"]))
    assert_equal "<div>\nfoo</div>", serialize(el("div", {}, ["\nfoo"]))
  end

  def test_escapes_attribute_values
    assert_equal '<div title="&quot;hi&quot;"></div>',
                 serialize(el("div", { title: '"hi"' }))
  end

  def test_skips_event_handlers
    html = serialize(el("button", { onclick: :handle }, ["Go"]))
    assert_equal "<button>Go</button>", html
  end

  def test_boolean_attribute_present_and_absent
    assert_equal '<input disabled="disabled">',
                 serialize(el("input", { disabled: true }))
    assert_equal "<input>",
                 serialize(el("input", { disabled: false }))
  end

  def test_void_element_self_closes
    assert_equal "<br>", serialize(el("br"))
    assert_equal '<img src="/a.png">', serialize(el("img", { src: "/a.png" }))
  end

  def test_blocks_javascript_uri
    assert_equal "<a>x</a>",
                 serialize(el("a", { href: "javascript:alert(1)" }, ["x"]))
  end

  def test_security_checks_are_case_insensitive
    assert_equal "<button>Go</button>",
                 serialize(el("button", { "ONCLICK" => "alert(1)" }, ["Go"]))
    assert_equal "<a>x</a>",
                 serialize(el("a", { "HREF" => "JAVASCRIPT:alert(1)" }, ["x"]))
  end

  def test_blocks_obfuscated_javascript_uri
    assert_equal "<a>x</a>",
                 serialize(el("a", { href: "java\nscript:alert(1)" }, ["x"]))
    assert_equal "<a>x</a>",
                 serialize(el("a", { href: "\x01javascript:alert(1)" }, ["x"]))
  end

  def test_blocks_srcdoc
    assert_equal "<div></div>",
                 serialize(el("div", { srcdoc: "<script>alert(1)</script>" }))
  end

  def test_rejects_invalid_attribute_name
    assert_raises(ArgumentError) do
      el("div", { 'x" autofocus onfocus' => "alert(1)" })
    end
  end

  def test_rejects_invalid_and_active_tag_names
    assert_raises(ArgumentError) { el('div><script>alert(1)</script><div') }
    assert_raises(ArgumentError) { el("script", {}, ["alert(1)"]) }
  end

  # --- ErrorBoundary ------------------------------------------------------

  class SsrBroken < Funicular::Component
    def render
      raise "ssr broken"
    end
  end

  class SsrGuardedPage < Funicular::Component
    def render
      div do
        h1 { "top" }
        component(Funicular::ErrorBoundary) { component(SsrBroken) }
        p { "after" }
      end
    end
  end

  class SsrCustomFallbackPage < Funicular::Component
    def render
      on_error = ->(error, info) { props[:seen] << [error.message, info[:component_class]] }
      component(Funicular::ErrorBoundary, on_error: on_error,
                fallback: ->(view, error) { view.p(class: "fb") { "no chart: #{error.message}" } }) do
        div { component(SsrBroken) }
      end
    end
  end

  class SsrBarePage < Funicular::Component
    def render
      div { component(SsrBroken) }
    end
  end

  def test_a_boundary_gives_its_fallback_and_the_page_goes_on
    html = nil
    Funicular.env = "production"
    _out, err = capture_io { html = serialize(SsrGuardedPage.new.build_vdom) }
    assert_includes html, "<h1>top</h1>"
    assert_includes html, "Something went wrong"
    assert_includes html, "<p>after</p>"
    # Not development: the message is in the log only.
    refute_includes html, "ssr broken"
    assert_equal "[Funicular] SSRTest::SsrBroken (render) raised RuntimeError: ssr broken\n", err
  ensure
    Funicular.env = nil
  end

  def test_a_boundary_uses_its_fallback_and_calls_on_error
    seen = []
    html = nil
    capture_io { html = serialize(SsrCustomFallbackPage.new(seen: seen).build_vdom) }
    assert_includes html, ">no chart: ssr broken</p>"
    refute_includes html, "<div>"
    assert_equal [["ssr broken", "SSRTest::SsrBroken"]], seen
  end

  def test_an_exception_with_no_boundary_goes_to_the_caller
    error = nil
    _out, err = capture_io do
      error = assert_raises(RuntimeError) { serialize(SsrBarePage.new.build_vdom) }
    end
    assert_equal "ssr broken", error.message
    assert_equal "", err
  end

  # --- Full SSR render (runtime + fixture app) --------------------------

  def test_render_injects_server_state
    result = Funicular::SSR.render(
      path: "/greet",
      state: { title: "Channels", items: [{ "id" => 1, "name" => "general" },
                                          { "id" => 2, "name" => "random" }] },
      source_dir: APP_DIR
    )

    assert_includes result[:html], "<h1>Channels</h1>"
    assert_includes result[:html], "general"
    assert_includes result[:html], "random"
    assert_equal GreetingComponent, result[:component]
  end

  def test_render_uses_initialize_state_without_injection
    result = Funicular::SSR.render(path: "/greet", source_dir: APP_DIR)
    assert_includes result[:html], "<h1>Default Title</h1>"
  end

  def test_render_unmatched_route_returns_empty
    result = Funicular::SSR.render(path: "/no/such/path", source_dir: APP_DIR)
    assert_equal "", result[:html]
    assert_nil result[:component]
  end

  def test_route_params_become_props
    # Renders without raising; :id from the path is passed as a prop.
    result = Funicular::SSR.render(path: "/greet/42", source_dir: APP_DIR)
    assert_includes result[:html], "greeting"
  end

  def test_query_in_the_path_joins_the_props
    result = Funicular::SSR.render(path: "/greet/42?tab=bom", source_dir: APP_DIR)
    assert_includes result[:html], "greeting"

    _component_class, params = Funicular.router.match("/greet/42?tab=bom&ids[]=1&id=9")
    assert_equal({ id: "42", tab: "bom", ids: ["1"] }, params)
  end

  # --- Single-component render (no route lookup) ------------------------

  def test_render_component_renders_by_name_without_a_route
    html = Funicular::SSR.render_component(
      "GreetingComponent",
      state: { title: "Embedded" },
      source_dir: APP_DIR
    )
    assert_includes html, "<h1>Embedded</h1>"
    assert_includes html, 'class="greeting"'
  end

  def test_render_component_passes_props_and_state
    html = Funicular::SSR.render_component(
      "ProbeComponent",
      props: { "label" => "From Props" },
      state: { note: "injected note" },
      source_dir: APP_DIR
    )
    assert_includes html, "<h2>From Props</h2>"
    assert_includes html, "<p>injected note</p>"
  end

  def test_render_component_uses_initialize_state_without_injection
    html = Funicular::SSR.render_component("GreetingComponent", source_dir: APP_DIR)
    assert_includes html, "<h1>Default Title</h1>"
  end

  def test_render_component_raises_on_unknown_component
    assert_raises(NameError) do
      Funicular::SSR.render_component("NoSuchComponent", source_dir: APP_DIR)
    end
  end

  def test_render_component_rejects_a_non_component_constant
    error = assert_raises(ArgumentError) do
      Funicular::SSR.render_component("String", source_dir: APP_DIR)
    end
    assert_match(/not a Funicular::Component/, error.message)
  end

  def test_symbolize_keys_handles_nil_and_string_keys
    assert_equal({}, Funicular::SSR.symbolize_keys(nil))
    assert_equal({ a: 1, b: 2 }, Funicular::SSR.symbolize_keys("a" => 1, "b" => 2))
  end

  # --- Runtime lifecycle flags -----------------------------------------

  def test_framework_reports_loaded_after_setup
    assert Funicular::SSR::Runtime.framework_loaded?
  end

  def test_reset_app_allows_rebooting_a_different_app
    Funicular::SSR::Runtime.boot!(APP_DIR)
    Funicular::SSR::Runtime.reset_app!
    # A second boot after reset re-`load`s the fixture, which redefines its
    # methods; that "method redefined" warning is expected here (it's the whole
    # point of reset_app!), so silence it rather than leak noise into the run.
    original_verbose = $VERBOSE
    $VERBOSE = nil
    begin
      Funicular::SSR::Runtime.boot!(APP_DIR)
    ensure
      $VERBOSE = original_verbose
    end
    assert Funicular::SSR::Runtime.framework_loaded?
  end
end
