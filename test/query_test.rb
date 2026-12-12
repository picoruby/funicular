class QueryTest < Picotest::Test
  def test_parse_reads_plain_pairs_as_strings
    assert_equal({ open: "1", tab: "bom" }, Funicular::Query.parse("?open=1&tab=bom"))
    assert_equal({ open: "1" }, Funicular::Query.parse("open=1"))
  end

  def test_parse_of_nothing_is_an_empty_hash
    assert_equal({}, Funicular::Query.parse(""))
    assert_equal({}, Funicular::Query.parse("?"))
    assert_equal({}, Funicular::Query.parse(nil))
  end

  def test_parse_decodes_keys_and_values
    assert_equal({ q: "hello world", name: "a&b=c" },
                 Funicular::Query.parse("?q=hello+world&name=a%26b%3Dc"))
    # A key and a value of UTF-8 text, 2 characters and 1 character.
    assert_equal({ "名前".to_sym => "値" },
                 Funicular::Query.parse("?%E5%90%8D%E5%89%8D=%E5%80%A4"))
  end

  def test_parse_of_a_key_without_a_value
    assert_equal({ flag: "", other: "" }, Funicular::Query.parse("?flag&other="))
    assert_equal({ a: "1" }, Funicular::Query.parse("?&a=1&&=x"))
  end

  def test_parse_reads_arrays_and_hashes
    assert_equal({ ids: ["1", "2"] }, Funicular::Query.parse("?ids[]=1&ids[]=2"))
    assert_equal({ ids: ["1", "2"] }, Funicular::Query.parse("?ids%5B%5D=1&ids%5B%5D=2"))
    assert_equal({ f: { status: "done", n: "2" } }, Funicular::Query.parse("?f[status]=done&f[n]=2"))
    assert_equal({ f: { a: { b: "1" }, tags: ["x", "y"] } },
                 Funicular::Query.parse("?f[a][b]=1&f[tags][]=x&f[tags][]=y"))
    assert_equal({ rows: [{ id: "1", n: "a" }, { id: "2" }] },
                 Funicular::Query.parse("?rows[][id]=1&rows[][n]=a&rows[][id]=2"))
  end

  def test_last_plain_value_wins
    assert_equal({ a: "2" }, Funicular::Query.parse("?a=1&a=2"))
  end

  def test_brackets_that_do_not_pair_up_stay_in_the_name
    assert_equal({ "a[": "1", "[b]": "2" }, Funicular::Query.parse("?a[=1&[b]=2"))
  end

  def test_build_writes_the_rails_parameter_names
    assert_equal("open=1&tab=bom", Funicular::Query.build({ open: 1, tab: "bom" }))
    assert_equal("ids%5B%5D=1&ids%5B%5D=2", Funicular::Query.build({ ids: [1, 2] }))
    assert_equal("f%5Bstatus%5D=done&f%5Btags%5D%5B%5D=x",
                 Funicular::Query.build({ f: { status: "done", tags: ["x"] } }))
    assert_equal("q=hello+world&name=a%26b", Funicular::Query.build({ "q" => "hello world", name: "a&b" }))
  end

  def test_build_does_not_write_nil
    assert_equal("a=1", Funicular::Query.build({ a: 1, b: nil }))
    assert_equal("", Funicular::Query.build({ b: nil }))
    assert_equal("", Funicular::Query.build({}))
  end

  def test_build_and_parse_are_inverse_for_strings
    params = { open: "1", ids: ["1", "2"], f: { status: "a b", tags: ["x", "y"] } }
    assert_equal(params, Funicular::Query.parse(Funicular::Query.build(params)))
  end

  def test_append
    assert_equal("/docs", Funicular::Query.append("/docs", {}))
    assert_equal("/docs", Funicular::Query.append("/docs", nil))
    assert_equal("/docs", Funicular::Query.append("/docs", { a: nil }))
    assert_equal("/docs?a=1", Funicular::Query.append("/docs", { a: 1 }))
    assert_equal("/docs?x=0&a=1", Funicular::Query.append("/docs?x=0", { a: 1 }))
  end
end
