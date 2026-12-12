# Tests for the schema requests of Funicular.load_schemas: each request
# has a task of its own, so the requests are out together.
#
# A fake fetch answers after 40 ms and counts the requests that wait at
# the same time. The page has no local database (REST only), so the
# barrier runs the block directly.
class SchemaRequestsTest < Picotest::Test
  FAKE_FETCH = <<~'FUNICULAR_SCHEMA_FETCH'
    (function () {
      // JS.document takes an instance of the global Document, and looks
      // for it only when a global Element exists too.
      globalThis.Element = class Element {};
      globalThis.Document = class Document {
        querySelector(selector) { return null; }
      };
      globalThis.document = new Document();
      globalThis.schemaWaiting = 0;
      globalThis.schemaMaxWaiting = 0;
      globalThis.schemaUrls = [];
      globalThis.schemaFailing = null;
      globalThis.fetch = function (url, options) {
        globalThis.schemaUrls.push(url);
        globalThis.schemaWaiting++;
        globalThis.schemaMaxWaiting =
          Math.max(globalThis.schemaMaxWaiting, globalThis.schemaWaiting);
        const name = url.split('/').pop();
        // 40 ms: the Node runner ends a run in which no task ran for
        // about 100 ms.
        return new Promise(function (resolve) {
          setTimeout(function () {
            globalThis.schemaWaiting--;
            if (name === globalThis.schemaFailing) {
              resolve(new Response('', { status: 500 }));
              return;
            }
            resolve(new Response(JSON.stringify({
              attributes: {
                id: { type: 'integer', readonly: true },
                name: { type: 'string' }
              },
              endpoints: {}
            }), { status: 200 }));
          }, 40);
        });
      };
    })();
  FUNICULAR_SCHEMA_FETCH

  COUNT = 6

  def setup
    JS.global.eval(FAKE_FETCH)
    define_models
    $srq_done = 0
    $srq_errors = nil
  end

  def teardown
    Funicular::DB.__reset_boot
    Funicular::DB.__reset_config
  end

  def define_models
    return if Object.const_defined?(:SrqModel0)

    COUNT.times { |i| Object.const_set("SrqModel#{i}", Class.new(Funicular::Model)) }
  end

  def models
    result = {}
    COUNT.times { |i| result[Object.const_get("SrqModel#{i}")] = "srq_#{i}" }
    result
  end

  def now
    JS.global.eval("performance.now()").to_f
  end

  def test_requests_are_out_together
    started = now
    Funicular.load_schemas(models) { $srq_done += 1 }
    elapsed = now - started

    assert_equal(COUNT, JS.global.eval("globalThis.schemaMaxWaiting").to_i)
    expected = (0...COUNT).map { |i| "/api/schema/srq_#{i}" }
    assert_equal(expected, JSON.parse(JS.global.eval("JSON.stringify(globalThis.schemaUrls)").to_s).sort)
    # One after another is 6 x 40 ms at least.
    assert_equal(true, elapsed < 200)
  end

  def test_the_caller_goes_on_after_every_schema_is_loaded
    Funicular.load_schemas(models) { $srq_done += 1 }
    # No wait here: load_schemas returned after the block ran.
    assert_equal(1, $srq_done)
    COUNT.times do |i|
      assert_equal(true, Object.const_get("SrqModel#{i}").new.respond_to?(:name))
    end
  end

  def test_one_failure_fails_the_round_and_names_the_schema
    JS.global.eval("globalThis.schemaFailing = 'srq_3'")
    Funicular::DB.configure do
      config.on_boot_error = ->(errors) { $srq_errors = errors }
    end
    Funicular.load_schemas(models) { $srq_done += 1 }

    assert_equal(0, $srq_done)
    assert_equal(1, $srq_errors.size)
    message = $srq_errors[0].message
    assert_equal(true, message.include?("srq_3"))
    assert_equal(true, message.include?("SrqModel3"))
    assert_equal(true, message.include?("HTTP 500"))
  end

  # A request task that dies settles its slot as a failure: the barrier
  # does not wait for it without end.
  def test_an_exception_in_a_request_task_settles_as_a_failure
    Funicular::DB.configure do
      config.on_boot_error = ->(errors) { $srq_errors = errors }
    end
    class << Funicular::HTTP
      alias_method :__srq_get, :get
      def get(url, headers: nil, &block)
        raise "request broke" if url.end_with?("srq_2")
        __srq_get(url, headers: headers, &block)
      end
    end
    begin
      Funicular.load_schemas(models) { $srq_done += 1 }
    ensure
      class << Funicular::HTTP
        alias_method :get, :__srq_get
      end
    end

    assert_equal(0, $srq_done)
    assert_equal(1, $srq_errors.size)
    message = $srq_errors[0].message
    assert_equal(true, message.include?("srq_2"))
    assert_equal(true, message.include?("RuntimeError: request broke"))
  end
end
