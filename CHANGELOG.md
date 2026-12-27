## [0.6.0] - Unreleased

### Changed (breaking)

- A REST call on an endpoint the schema does not declare raises
  `Funicular::Model::EndpointError` instead of silently doing nothing. The
  message lists the endpoints the schema has and the Rails action a route
  would need.
- The `error` a REST callback receives may be a `Funicular::Model::Errors`
  now: a response with `{ errors: { attribute => [messages] } }` (what
  `render json: { errors: record.errors }` produces) lands on the record's
  `errors` and is yielded as-is, exactly like a client-side validation
  failure. `Errors#to_s` joins the full messages, so string interpolation of
  an `error` keeps working; call sites that branch on `error.is_a?(String)`
  must handle both.
- A path placeholder the call cannot fill (`Comment.all` against
  `/posts/:post_id/comments` without a `post_id`) raises `ArgumentError`
  instead of sending the literal `:post_id`.
- A `patch` that a lifecycle hook calls during an update
  (`component_will_update`, `component_updated`, a child's
  `component_mounted`) is applied. It was ignored. A hook that patches with
  a condition (`patch(width: w) unless state[:width] == w`) now works. A
  hook that patches in every update never settles, and raises
  `Funicular::UpdateLoopError` after 50 renders in a row: give the patch a
  condition.
- A child component that gets a lambda from its parent
  (`component(Row, on_pick: -> { ... })`) keeps its instance and its state
  when the parent renders again. The parent made a new child in every
  render, because a lambda is a new object each time: the child lost its
  state and ran `component_mounted` again. The child now renders with the
  new props and binds its events again. A change of a data prop still makes
  a new child, unless the child has `preserve: true`. To get a new child on
  purpose, change its `key:`.
- `Component#updating?` is false in `component_updated` and in the
  `component_mounted` of a child that an update added. These hooks now run
  after the update. A page that navigates from `component_mounted` under a
  layout keeps the mounted layout chain; the router mounted a new chain.
- `tag(:svg)` raises `ArgumentError`. It made an HTML element that a
  browser does not draw. Use `svg(props) { |s| ... }`. An HTML tag helper
  directly in an SVG element (`tag(:rect)` in the block of `svg`) raises
  for the same reason.
- `svg` and `svg_tag` are reserved names in a component. A component that
  defines a method with one of these names raises `DSLCollisionError`.
- `link_to` and `button_to` stop the propagation of their click. A handler
  on an ancestor (an `onclick` on the table row of the link) no longer
  runs for a click on the link. A listener that needs these clicks (one on
  `document` that closes a menu) does not get them: pass
  `stop_propagation: false` to the link.
- The query string of the location is part of a page's props:
  `/drawings?open=2` gives `props[:open] == "2"`. A page that read a prop
  with the name of a query key gets a String there now. A value of the
  path wins over a query value of the same name.
- A Model GET writes an Array parameter as `ids[]=1&ids[]=2` and a Hash
  parameter as `f[status]=done` (the Rails parameter names). An Array was
  `ids=1&ids=2`, of which Rails reads the last value only, and a Hash was
  its `inspect` text. A `nil` parameter is not written; it was the bare
  key.
- A page under a layout has `props[:preserve] == true`. `outlet` sets it
  to keep the page when only the query changes.
- Under a layout, each path has its own page instance. Two paths with the
  same component class and equal props kept one instance before.
- A component that is the root of its parent's render is replaced when
  its `key:` changes, `preserve: true` or not.
- An `onclick:` passed to `link_to` or `button_to` runs before the
  navigation or the request. It was dropped without a trace.
- A handler does not run on a component that is no longer mounted. An
  event that waited in its queue while another handler unmounted the
  component is dropped.
- `Funicular::HTTP::Response#error?` takes an empty value under `"error"`
  or `"errors"` (`nil`, `false`, `""`, `[]`, `{}`) as no error, and it
  returns `true` or `false`. A 2xx response for a record with
  `errors: []` was a failure.
- `Funicular::HTTP::Response#error_message` always returns a message when
  `error?` is true. For an error status with no message in the body (an
  HTML error page, an empty body, an empty value) it returns the status,
  `"HTTP 500"`. It returned `nil`, so the block of a Model call received
  `(nil, nil)`: a block that reads only `error` took the failure as a
  success. Code that reads `response.error_message || "a text"` now shows
  `"HTTP 500"` and not the text.
- The value of a tag's block is a child only when it is a String, a
  number, a VNode or a component class, or an Array of those. Any other
  value was drawn as its `to_s` text: the Array that an `each` returns
  when it made no element, `true`, a Symbol, a Hash.
- `text_node` is a reserved name in a component. A component that defines
  a method with this name raises `DSLCollisionError`.
- A page that raises in its render or its mount no longer leaves an empty
  screen. The router puts an error page in its place, and the layouts stay
  (see `router.error_page` below). An exception of a layout still stops
  the application.
- The same holds after the mount. A render or a hook of the page, of a
  component in it or of its layouts that raises in a later update (a
  patch from an event handler, a timer, a Cable message or the callback
  of a request) puts the error page in the place of the page. The router gives the page a boundary of its own, so
  an `ErrorBoundary` in the page takes the exception first. An exception
  of the code of an event handler itself is not caught, as with an
  `ErrorBoundary`.
- A path that no route matches shows a not-found page, and the console
  gets `[Funicular] No route matches /path` as an error. The router did
  nothing for such a path: a direct visit left an empty screen, and a
  navigation from a page changed the URL and kept the old page (see
  `router.not_found` below).
- In development, a page with `picoruby_include_tag` raises
  `Funicular::CompileError` while the sources do not compile. The error
  page of Rails shows what mrbc wrote. The page rendered before, and the
  browser ran the `app.mrb` of the last compile that passed. A page
  without the tag and an API response are as before.
- `Funicular::Compiler` raises `Funicular::CompileError` (a `RuntimeError`,
  with `#output`) when mrbc fails.
- The default fallback of `Funicular::ErrorBoundary` shows the class and
  the message of the exception in development only. It showed them in
  every environment.
- `Funicular::ErrorBoundary` takes more exceptions of the components in
  its block. It took only an exception of a render that the boundary
  itself was a part of. It now also takes:
  - an exception of a render that a `patch` of a component in the block
    started (the `patch` raised to its caller, and a new component that
    raised left the DOM changed in part)
  - an exception of `component_mounted` or `component_updated` of a
    component in the block

  The boundary puts its fallback in the place of its whole block, and the
  `patch` returns to its caller. An exception of an event handler, or of
  a callback that does not render, is not taken.
- The console gets an exception that an `ErrorBoundary` took, as an error
  with the same text as without a boundary
  (`[Funicular] Chart (render) raised ArgumentError: ...`). It got
  nothing unless `on_error` wrote it.
- `Funicular::ErrorBoundary` works in the HTML of the server
  (`Funicular::SSR.render`, `HTMLSerializer`). An exception of a
  component in its block gives the HTML of the fallback, and the other
  parts of the page are in the result. The standard error (the log of the
  server) gets the exception. Such an exception went to the caller of
  `SSR.render`, as one with no boundary around it still does.
- A component in an element that a patch removes or replaces now
  unmounts: `component_will_unmount` and `component_unmounted` run, and
  its watches end. The same holds for a component below a component that
  leaves. Only a component that was itself the removed node unmounted.
- A `destroy` of a REST model that gets 404 or 410 is a success: the
  callback gets `true`, and the replica row is deleted. The callback got
  the error, and the row stayed in the replica. A DELETE that the app sent
  again after the response of the first one was lost thus left a row that
  the server did not have, and no fetch removed it.
- A fetch of a replica model removes the rows that the server deleted.
  Each path remembers the ids that its last response listed. A row that
  the path lists no more, and that no other path of the model lists,
  leaves the replica. A fetch never deleted a row, so `Model.local` and
  `watch` showed a row that another user or a job deleted. A `destroy`
  whose snapshot a crash lost brought the row back for good. A row that
  moved to a path the app did not fetch again (the next page) is absent
  until the app fetches that path.
- The first boot after the upgrade rebuilds the replica one time, so the
  first paint of that boot has no replica rows. The replica of an older
  release has rows that no path lists, and a fetch cannot remove such a
  row. `storage :local` data is not affected.
- A row of a `create` joins the path of its POST when the app fetched that
  path before, and the `ETag` of the path ends. The next `all` of the path
  is unconditional. The index before a `create` and after a deletion of
  the new row on the server is the same, so the old `ETag` got a 304 and
  the row stayed.
- A GET of a replica model that gets 404 or 410 removes rows. `find` and
  `reload` delete the row that they name. `all` removes the rows that its
  path listed, when no other path lists them. An `update` that gets 404 or
  410 deletes the replica row. The callback gets the error as before.
- A replica snapshot that cannot be read or used does not fail the boot.
  The page starts with an empty replica, and the writer tab deletes the
  snapshot. The boot failed, and the only recovery was `Funicular::DB.wipe`,
  which deletes the data of `storage :local` models too.

### Added

- `binding.irb` in the code of the application starts IRB of CRuby in the
  terminal of the PicoRuby debugger (the DevTools extension 0.3.0 or
  later), in development. The gem carries `irb-gems.json`, the Ruby files
  of IRB and its gems (5.8 MB), beside the debug build:
  `rake funicular:install:wasm` puts it in `public/picoruby/debug/`, and the
  first `binding.irb` of a page fetches it. Call `binding.irb` in an event
  handler or in a method that it calls. A handler with `sync: true` cannot
  wait.
- `router.error_page(MyErrorPage)` sets the component that takes the place
  of a page that raised. It gets the props `error`, `place` (the component
  and the phase, `"CellPicker (render)"`), `location` and `retry` (a Proc
  that mounts the page again). Without the call the router uses
  `Funicular::ErrorPage`: the exception with a Retry button in
  development, `Something went wrong.` with a Reload button in the other
  environments. A navigation to another page removes it.
- `router.not_found(MyNotFoundPage)` sets the page for a path that no
  route matches. It gets the prop `location`. Inside a `router.layout`
  block the page shows under the layouts of that block, outside of it
  alone. Without the call the router uses `Funicular::NotFoundPage`, with
  no layout: the path and the routes in development, `Page not found.` in
  the other environments.
- `text_node(value)` puts a text node at its place in a block, for text
  beside an element: `p { strong { "Note" }; text_node " read this" }`.
  The value of a block is its text only when the block makes no element.
  In development, a block that makes an element and then gives a String
  tells on the console that the String is not drawn, once for each
  component class.
- `component_updated` can take the props and the state of the render
  before: `def component_updated(prev_props, prev_state)`. A page reads
  them to load again when its query changes
  (`prev_props[:tab] == props[:tab]`). `prev_state` is a Hash. A hook with
  no parameter is called as before.
- Router: a route helper takes a Hash for the query:
  `routes.drawings_path(open: 2)` is `/drawings?open=2`, and
  `routes.drawing_path(1, tab: "bom")` is `/drawings/1?tab=bom`.
  `Router#current_search` and `Router#current_location` tell the query
  and the path with its query.
- `Funicular::Query.parse`, `build` and `append` read and write a query
  string with the Rails parameter names (`ids[]`, `f[status]`).
- `Funicular::SSR.render(path:)` takes a path with a query
  (`request.fullpath`), and the query joins the props as in the browser.
- `stop_propagation:` on an element keeps its events from the handlers of
  the ancestors: `button(onclick: -> { remove(row) }, stop_propagation:
  true)`. `true` stops every event the element has a handler for; a Symbol
  or an Array names the events (`:click`). A handler runs as a task after
  the event dispatch, so `event.stopPropagation` in a handler is too late;
  the listener stops the event in the dispatch (needs the
  `stop_propagation:` option of `JS::Object#addEventListener` in
  picoruby-wasm). The prop is not written as an HTML attribute.

- `Funicular::HTTP.post`, `patch` and `put` send a multipart body:
  `HTTP.post(url, form: { title: "x", file: js_file })`. A JS `File` or
  `Blob` stays a JS object, so its bytes never become a Ruby String. The
  keys follow the Rails parameter names: a Hash value makes `doc[title]`,
  an Array value makes `tags[]`, `nil` is not sent. A JS `FormData` as the
  body goes as it is. The response is the usual `HTTP::Response`.
- SVG: `svg(props) { |s| ... }` makes an `<svg>` element that a browser
  draws. The block takes a builder, and every method of the builder makes
  an SVG element: `s.rect(x: 0)`, `s.g { s.text(x: 0) { "label" } }`. The
  names stay off the component, so `text`, `line` and `path` do not collide
  with the methods of an application. HTML goes in `s.foreignObject` with
  the usual tag helpers. `svg_tag(:g) { |s| ... }` makes any SVG element,
  for a component that has one as its root. The browser side makes these
  elements with `createElementNS`; an `<svg>` built with `tag(:svg)` was an
  HTML element and showed nothing.
- Object-REST Mapper: endpoints derive from the Rails routes.
  `Funicular::Schema.build(Post, attributes: ...)` walks the application's
  routes to the model's controller (`Post` -> `posts`, `Admin::Post` ->
  `admin/posts`): index/show/create/update/destroy become
  all/find/create/update/destroy, and every other action keeps its name
  (`get :avatar, on: :member` -> `"avatar"`). Escape hatches: `controller:`
  names another controller, `endpoints:` aliases a route (`"current" =>
  "sessions#show"`), writes one by hand, or hides a derived one (`nil`), and
  `routes: false` turns derivation off. `model_class` may be `nil`. An
  explicit `endpoints: {}` declares a model with no REST side. Optional
  groups (`scope "(:locale)"`, `get "archive(/:year)"`) derive in their
  short form, and a glob route (`*path`) derives no endpoint.
- Associations derive from the server. `Funicular::Schema.build` reads the
  ActiveRecord reflections and sends each `belongs_to` whose foreign key is
  an exposed attribute; the client defines the reader (`comment.post`) and,
  for a conventional foreign key, the inverse `has_many` on the target
  (`post.comments`). Both ends must be replica models the client carries,
  matched by the class name ActiveRecord resolves. Local and ephemeral
  models never take part. An app without the local database derives
  nothing.
  - The derived readers live in a module the class includes. A
    hand-written declaration, an attribute, or a method of the same name
    wins by method lookup, in any order.
  - An entry of the model's own schema outranks an inverse, whichever
    schema arrives first. Between two inverses, the first one stays.
  - A schema that loads again replaces what the previous load derived.
  - The development console says why an association did not derive.
  - `associations: false` turns it off, and `associations: { "author" =>
    nil }` hides one. A hand-written entry adds one; `Schema.build`
    checks it, including that a `belongs_to` foreign key is an attribute.
  - Polymorphic, composite-key, and non-`id` `primary_key:` associations
    do not derive, nor does one whose class does not load.
- Path placeholders fill from the call: `Comment.all(post_id: 3)` requests
  `/posts/3/comments` and keeps the other params as the query string;
  `Comment.create(post_id: 3, body: "..")` posts to `/posts/3/comments`;
  `Comment.find(7, post_id: 3)`, `Comment.destroy(7, post_id: 3)`, and the
  instance methods fill from attributes. `find` sends the other params as
  the query string, like `all`; `destroy` raises `ArgumentError` on a
  keyword the path does not take. The last placeholder takes the id
  when nothing else fills it, whatever the route calls it (`resources
  :pages, param: :slug`). A parent placeholder never takes the id. The
  instance methods build the path from the stored values, so
  `page.update(slug: "new")` requests the old slug.
- `all(endpoint_name:)` and `create(endpoint_name:)` reach collection and
  member routes beyond the canonical five, like `find(endpoint_name:)`.
- Conditional GET: a replica model remembers the `ETag` of every GET (in
  the replica database, per user namespace, keyed by table and path) and
  sends `If-None-Match` next time. On a `304 Not Modified`, the model
  answers from the replica rows the previous response listed, with no write
  and no change event. Rails answers 304
  through `Rack::ETag` and `Rack::ConditionalGet` with no controller code;
  `stale?`/`fresh_when` skip the query and rendering too. The model never
  remembers a response with `Cache-Control: no-store`. Ephemeral models and apps
  without the local database keep the unconditional GET.
- Replica rows merge per attribute. A fetched row writes only the
  attributes it carries (`INSERT ... ON CONFLICT DO UPDATE`), so an index
  summary without the body and a show detail without the excerpt build one
  complete row instead of blanking each other's columns. An attribute sent
  as `null` is still written as NULL. The server must send a cleared
  attribute as `null`: a key the response omits keeps its old value, so do
  not drop nil keys (Jbuilder `ignore_nil!`) from a replicated resource.
- `Model.absorb(rows)`: apply rows the page already holds (the state a
  server-rendered page arrived with) to the replica, as a fetch would, so a
  `watch` on a hydrated page starts from them instead of an empty table.
  With the params of `all` (`Comment.absorb(rows, post_id: 3)`, or `{}` for
  the index without params), the rows are the response of that path: a row
  that the path listed before and does not list now leaves the replica.
- The console says when a page runs `volatile` because the Web Locks API is
  unavailable. A page of plain HTTP on a host other than `localhost` is the
  usual cause: the browser gives the API only to a secure context.
- `config.replica_version`: change the value, and each client rebuilds its
  replica empty one time, at its next boot. Use it when the schema is the
  same and the rows are unfit all the same: a wrong `ETag` kept old values,
  or a column changed its meaning. The `storage :local` data stays.
- `HTTP::Response#etag`, `#not_modified?`, `#no_store?`, and
  `HTTP.get(url, headers:)`.
- `Funicular::Model::Errors.from_hash` and `Errors#to_s`.
- The bundled PicoRuby runtime has more `Enumerable` and `Array` methods:
  `count`, `sum`, `sort_by`, `group_by`, `none?`, `find_index`, `flat_map`,
  `each_slice`, `zip` and others. The runtime before it raised
  `NoMethodError` for them.
- The compiler stops on an application class that takes the name of a
  built-in class or module of PicoRuby, for example
  `class Task < Funicular::Model` (`Task`, `Thread`, `File`, `Time` and
  `Data` are built in). Such a file compiled, and the browser then raised
  `superclass mismatch for Task`. The message names the file and the
  line, and shows the way out: another name with `table_name "tasks"`, or a
  module of the application. `rake copy_wasm` writes the list of built-in
  names from the runtime. The check needs the `prism` gem (a default gem
  from Ruby 3.3), and the gem depends on it.
- A file loads after the files that define the superclass and the included
  modules of its classes. `components/docs/panel.rb` with
  `class Panel < RequestPanel` loads after
  `components/requests/request_panel.rb`; the order of the paths gave a
  `NameError` in the browser. The change is in `models`, `stores` and
  `components`, each apart, and the SSR runtime and the test runner use
  the same order. An application that loads today keeps its order. The gem
  depends on `prism` for this.
- 21 tags in the bareword DSL: `b`, `i`, `em`, `strong`, `small`, `mark`,
  `sub`, `sup`, `pre`, `blockquote`, `figure`, `figcaption`, `picture`,
  `dl`, `dt`, `dd`, `fieldset`, `optgroup`, `datalist`, `tfoot` and
  `iframe`. A component that defines a method with one of these names now
  raises `DSLCollisionError` when it loads: rename the method, or declare
  `allow_dsl_override`. Any other element still goes through `tag`:
  `tag(:details) { tag(:summary) { "More" } }`.

### Fixed

- `Funicular.env` in the browser is the environment of the Rails server.
  The compiler gave mrbc the file that sets `ENV['FUNICULAR_ENV']` as the
  last file. A file of the application that loads before it and calls
  `Funicular.env` (`Funicular.start` in an initializer) fixed the value to
  `development`. In production, the error page showed the exception to
  the user, and every other `Funicular.env.development?` branch took its
  development side. The compiler now gives this file first.
- A `preserve: true` child that raises in its render, when its parent
  patches, is named on the console and on the error page as
  `Child (render)`. The parent was named (`Parent (update)`). The nearest
  `ErrorBoundary` around the child takes the exception. The exception
  skipped a `preserve: true` boundary, and the page went to the error
  page.
- One exception is one line on the console, at the first place that
  reports it. The callback of a request, the event handler that started
  the request, and the mount of a component that waited for it each
  wrote a line of their own: 2 or 3 lines for one exception.
  - An event handler does not raise the exception again after its line.
    The JS bridge wrote it once more as `Callback <id>: ...`, with no
    component. The page stays, and the next event runs, as before.
  - The `place` prop of the error page is the place of that line. For
    an exception of the code of a callback, also one that
    `component_mounted` waited for, it is `the callback of GET /path`.
- A GET of a replica model (`all`, `find`) that a write of the same model
  overtook does not go into the replica. The GET is sent once more. Such a
  response put rows older than the write into the replica: an index that
  left before a `destroy` brought the deleted row back, and no later fetch
  removed it.
- A patch that replaces a component of a hydrated page puts the new node
  in its place. The place stayed empty: a component that a hydrate made
  took its own DOM node out when it unmounted, and the patch then found
  no node to replace. A page that a mount rendered was not affected.
- `Funicular::FileUpload.upload_with_formdata` waits for the response. It
  polled for 10 seconds and then returned without a call of its block: a
  large file or a slow line left the page with no result. It sends through
  `Funicular::HTTP` now, with no `<script>` element and no time limit of
  its own. An error status with no `error` key in the body reports
  `{"error" => "HTTP 500"}`; it looked like a success. The session check
  of every other request applies to it too.
- The bundled PicoRuby runtime has no limit for the length of a String.
  The limit was 1 MiB: a response body over it (`Model.find` of a large
  record) stopped the whole application with `RuntimeError: unreachable`.
  A promise result that the runtime cannot make into a Ruby value now
  raises in the task that waits for it.
- The bundled PicoRuby runtime starts a task at once when a promise
  settles or an event arrives. The task waited up to 4 ms for a timer:
  each `await` and each event handler started that much later. Requests
  that run one after another are about 3 ms faster each.
- A 304 was answered with a value that its path did not send. The rows
  that answer a 304 are shared, and the response of another path, of a
  `create` or of an `update` wrote the same row. A write that replaces a
  value of a row now ends every `ETag` entry of that table, so the next
  GET of each path is unconditional. A `NULL` that gets a value does not
  end the entries.
- `Funicular.load_schemas` sends the schema requests together, one task
  for each request. It sent them one after another, so the wait was the
  sum of all the round trips. In a measurement of the two ways in Chrome
  (85 requests, a server that answers in 40 ms), the time went from 3.8 s
  to 0.6 s. The caller continues after all schemas are loaded, as before.
- A navigation that changes only the query (`/drawings?open=1` to
  `/drawings?open=2`, by `link_to`, `navigate` or the back button)
  renders the page. The router compared the path alone and did nothing,
  so the address bar and the page disagreed. The page keeps its instance
  and its state, and it renders with the new props; a navigation to
  another path makes a new page, as before.
- A click on a `link_to` in an element with an `onclick` ran both
  handlers, in no fixed order: the handler of the row ran on a component
  that the navigation had unmounted (`NoMethodError` on its state), or it
  navigated first and the link went to the wrong page.
- `Component#patch` keeps a patch that arrives while the component is
  updating. It was dropped without a trace. The usual case: a child loads
  its data in `component_mounted`, the fetch suspends the task, and that
  task is the one inside the parent's `patch`; every `patch` on the parent
  until the response (an `oninput` handler, a `form_for` field) was lost.
  The lifecycle hooks now run after the update, so such a patch renders at
  once.
- A render that runs while a child's `component_mounted` is suspended (a
  suspense resource that resolves, for example) no longer mounts the new
  children a second time. The component kept the old virtual DOM until
  the hooks returned.
- A child with `preserve: true` calls the lambda of the parent's last
  render. A handler bound straight to a prop (`onclick: props[:on_pick]`)
  kept the lambda of the render that first made the element.
- The component highlighter no longer changes the `position` of a component
  root. `funicular_debug.css` set `position: relative !important` on every
  root, so a root with `position: fixed`, `absolute` or `sticky` (a modal
  overlay, for example) lost its layout in development only. The rule now
  has a specificity of 0 (`:where()`), and applies only to a root that has
  no `position` of its own. Run `rake funicular:install:debug_assets` again
  after the update: the task copies the stylesheet into the application.
- `Funicular::Testing::DOMTest#input` sets the value it is given. In the
  Node runner it typed the string `"undefined"` for every value.
- The `data-event-listeners` debug attribute goes away with the handlers.
  An element that had an event handler kept the attribute after a render
  that bound none.
- `rake funicular:compile` no longer stops with `Stack overflow detected`
  on an application of a few hundred files. The loader of mrbc copies every
  argument onto a 64 KB stack, and the compiler gave it the absolute path
  of each file. The compiler runs mrbc in the root of the application (the
  source directory outside Rails) and gives it relative paths. The bundled
  mrbc has an 8 MB stack. In a debug build, the file names in a backtrace
  are relative for the same reason (`app/funicular/components/a.rb`).
- An exception of the application in the block of `Funicular.load_schemas`
  (the first render, most of the time) reaches the caller. The block ran in
  the callback of the last schema response, so the message named that
  request (`GET /api/schema/x callback raised ...`), and the task of the
  request swallowed the exception. The block runs after the requests, in
  the task that called `load_schemas`.
- The exceptions that Funicular reports go to the standard error, which a
  browser shows with `console.error`. They went out with `puts`
  (`console.log`), so a tool that collects errors did not see them. The
  reports are: the callback of an HTTP request, an event handler,
  `Funicular.start`, the `on_error` callback of an `ErrorBoundary`, and
  Cable. The lines start with `[Funicular]`.
- An exception in a render, a mount, an update or a hydrate names its
  component: `[Funicular] CellPicker (render) raised ArgumentError: ...`.
  The innermost component is the one named, and an exception is reported
  one time.
- The development middleware compiles a failed set of sources one time. It
  tried again on every request, so each request of an application that did
  not compile took the time of a compile. The next compile waits for a
  change of the sources.
- The development middleware compiles again when a source file goes away.
  It compared the newest mtime only, which a deleted file does not change.
- An `app.mrb` that the middleware did not write (a `rake funicular:compile`
  by hand) reaches the browser without a restart of the server. The
  middleware drops the fingerprint that Propshaft keeps when the file
  changes.
- `Funicular.window_state` reads a string that holds half of a surrogate
  pair, which JavaScript allows. U+FFFD takes the place of the half. The
  string was invalid UTF-8.

### Deprecated

- `Funicular::Store` (`Store::Singleton`, `Store::Collection`). It still
  works, and a later release removes it. Its keys have no user namespace,
  so the data of one user stays for the next user unless the app clears
  it. Use a `storage :local` model instead. docs/local_database.md
  ("Relationship to `Funicular::Store`") maps each Store feature to its
  replacement. The removal does not wait for `refresh :live` any more.

### Removed

- The `.picoruby-devtools-selected` rules of `funicular_debug.css`. The
  DevTools extension no longer sets that class.
- `Funicular::FileUpload::JS_HELPER_CODE` and the JS function
  `window.funicularFormDataUpload`. `Funicular::FileUpload.mount` stays
  and does nothing.

## [0.5.2] - 2026-09-29

### Added

- Nested router layouts: `router.layout(Component) { ... }` and
  `Component#outlet`. Each layout renders the next, or the matched page, at
  `outlet`. Navigating under the same outermost layout re-renders it in place
  and the differ patches only what changed, instead of remounting the page; a
  different outermost layout remounts the chain. Navigation guards and
  `beforeunload` see the page, not a layout. Routes outside any layout block are
  unchanged. Hydration into a layout falls back to a fresh render, and SSR
  renders the page without its layouts, so such pages re-render on load and
  the server-seeded state is not applied.

### Fixed

- Text content is patched in-place instead of replacing the DOM node. Text
  vnodes and raw String children emitted `:replace`, so every text change
  destroyed the node and detached anything referencing it.
- `nil` and `false` children keep their slot as an empty text node, so a
  conditional child no longer shifts its siblings and forces their subtrees to
  be rebuilt, and the `cond && node` pattern no longer renders the literal text
  "false" when `cond` is falsy.
- Event handlers, refs and child hydration pair vnode children with
  `childNodes` instead of element-only `children`, so elements after a text
  sibling are no longer skipped.
- `HTMLSerializer` emits `<!---->` for empty slots and between adjacent texts,
  except inside `textarea`, `title` and `style`. Hydration restores them to
  one node per vnode child.
- `HTMLSerializer` doubles a leading newline inside `pre`, `textarea` and
  `listing`. The HTML parser drops one newline after those start tags, so
  the server DOM lost the newline the client VDOM expects.

## [0.5.1] - 2026-09-17

A patch release: keyed-list patching fixes surfaced by real applications,
a DevTools inspector crash, and a single source of truth for the version.

### Fixed

- Keyed child reordering: kept children whose position changed between
  renders were updated in place but never moved, so a keyed list that
  reordered its items rendered in the old order. The patcher now places
  kept and inserted children at their new index in one pass. Unmoved
  children are left untouched: the browser's `insertBefore(node, node)`
  counts as a detach and re-attach, which reset focus, restarted CSS
  transitions and reloaded iframes on every keyed render. The live child
  order is tracked in a Ruby array built from the snapshot instead of
  re-reading `childNodes` per op, which was O(n^2) across the wasm
  boundary and leaked JS object references.

- Keyed diffs remove unmatched raw String children. A text child that no
  new child matched (a `'Loading...'` placeholder followed by a keyed
  list, say) survived every keyed re-render and stayed in the DOM
  forever. Only nil slots are skipped now.

- The DevTools inspector bounds the depth of instance-variable
  inspection. `Object#inspect` on a component's `@runtime` recursed
  through the router, the mounted component and its whole VDOM tree and
  overflowed the wasm C stack, which showed up later as garbage values,
  `TypeError` from `<=>` and GC crashes after clicking a component in the
  PicoRuby debugger panel. Leaves are inspected in full; containers and
  objects past a fixed depth and item count are summarized, and
  BasicObject proxies (style accessors) are named rather than inspected.

### Changed

- `Funicular::VERSION` is defined once, in `mrblib/version.rb`, and is
  compiled into PicoRuby.wasm. `lib/funicular/version.rb` requires it,
  so the CRuby gem and the browser runtime can no longer disagree (they
  had drifted to 0.5.1 vs 0.5.0). `Funicular.version` in the browser now
  reports the released version.

- `Funicular::VDOM::Element#==` is public. It was declared under
  `private`, which mruby honors for operator calls, so element
  comparison behaved differently between CRuby (SSR) and the browser.

## [0.5.0] - 2026-08-13

The local database release: an ActiveRecord-like, reactive local store on
in-browser SQLite (picoruby-sqlite3), with the Rails server as the source
of truth. Plus the first round of fixes and API gaps surfaced by building
a real shop on the framework.

### Added

- `Funicular::StyleValue#+`: styles now support one-off class
  additions (`styles.field + " col-span-2"`) instead of raising
  NoMethodError. `+` concatenates verbatim like String#+, accepts
  String or StyleValue, and raises TypeError for anything else
  (matching String#+ instead of silently to_s-ing mistakes); `|`
  remains the space-joining combinator. `to_str` is deliberately not
  defined: the mruby client's String#+ never coerces implicitly, so
  defining it on CRuby would let SSR accept `"base " + styles.field`
  while the browser raises; both VMs reject that form identically
  instead.

- Navigation guard: a component can veto leaving by overriding
  `navigation_guard` to return a confirmation message (nil allows).
  The router consults it before `navigate` (including `link_to
  navigate: true`), on browser back/forward (restoring the history
  entry when the user stays), and through a synchronous `beforeunload`
  listener for reload / tab close via the browser's native dialog.
  `Funicular.confirm_handler=` injects the dialog for tests or custom
  UIs; SSR never blocks. The guard must not suspend.

- `Funicular::SSR.render_component(component_name, props:, state:)`:
  render one component to static HTML with no route lookup, so a
  server-rendered (ERB) page can embed a Funicular component -- a shared
  site header, say -- instead of duplicating its markup. The component
  is named by string and resolved after `boot!` (host apps keep
  app/funicular out of Rails autoloading); a constant that is not a
  `Funicular::Component` subclass is rejected with ArgumentError. No
  hydration and no handler binding: links work, onclick does not.

- `Funicular::Testing::DOMTest` gains the negative assertions
  `assert_no_selector` / `assert_no_text` and a `selector_count` helper;
  "this must NOT render" was previously untestable without hand-rolled
  JS.eval node counting.

- `Funicular::Testing.ensure_compiled!`: one call in a test helper that
  syncs plugin assets and recompiles app.mrb when sources are newer,
  replacing the boilerplate every host app grew by hand. Plain
  controller tests that render `funicular_plugin_include_tags` no
  longer fail order-dependently on unsynced plugin CSS.

- `Funicular::HTTP::Response#body` as an alias of `#data`: components
  reach for the universal name first, and the resulting NoMethodError
  used to vanish inside the JS bridge as a silently frozen page.

- The SQLite local-database subsystem is now globally opt-in through
  `config.local_database = true` and defaults off. REST-only applications do
  not start SQLite, IndexedDB, Web Locks, replica write-through, or session
  epochs. Opted-in applications must also declare `config.user_key` or
  `config.anonymous_only = true`; existing snapshots are retained while the
  feature is disabled.

- Design documentation for the local database layer:
  `docs/local_database.md` is the user-facing API contract (source-of-truth
  contract, `storage`/`refresh` declarations, `migrate` blocks, `.local`
  Relations, `watch`, persistence/durability, namespaces and tabs, session
  epoch, SSR constraints); `docs/architecture.md` gains the
  contributor-facing invariants.
- `Model.all(params)` now forwards `params` as a percent-encoded query
  string (`Post.all(page: 2)` -> `GET /posts?page=2`) via the new
  picoruby-uri gem's CRuby-compatible `URI.encode_www_form`. The argument
  existed before but was silently ignored.
- The local-query foundation (`mrblib/db.rb`, `mrblib/relation.rb`):
  `Funicular::Relation`, the lazy chainable query builder behind `.local`
  (where/order/limit/offset; hash, IN, BETWEEN, IS NULL, and raw-fragment
  conditions; each/to_a/first/count/exists?/find/find_by/delete_all), the
  `Funicular::DB` error vocabulary, and the shared boolean/datetime codec
  (`true`/`false` <-> 1/0, `Time` <-> UTC ISO 8601 TEXT) used on both the
  SQLite and REST boundaries. The model-layer wiring (`storage`, `.local`)
  arrives in a following change; the gem now depends on picoruby-sqlite3.
- The model declaration DSL: `storage :replica (default) | :ephemeral |
  :local do ... end` (with `migrate N [, reset: true] do |t| ... end`
  blocks recorded at class eval and version rules -- baseline and
  contiguity -- validated there), `refresh :manual` (`:auto`/`:live`
  raise "not yet supported"), `table_name` (naive pluralization +
  override), and the `.local` entry point returning a whole-table
  `Funicular::Relation` (NoTableError on ephemeral models). Replica
  column metadata derives from the server schema (binary attributes
  excluded); materializing a query before `Funicular::DB.boot` (a later
  change) raises `Funicular::DB::UnavailableError`.
- Associations: `belongs_to :user` and `has_many :comments` as local-query
  sugar over the `<name>_id` convention -- `post.user` reads
  `User.local.find_by(id: post.user_id)`, `post.comments` returns the
  chainable `Comment.local.where(post_id: post.id)` Relation (usable in
  `watch`). `class_name:` and `foreign_key:` override the conventions;
  `through:`, eager loading, and polymorphic associations raise as
  unsupported in v1. Targets resolve lazily at first read, so model files
  may load in any order, and a declaration whose name collides with a
  column, a REST attribute, another declaration, or a `Funicular::Model`
  instance method is refused instead of silently shadowing it.
- The client-only-table migration machinery: `Funicular::DB::TableBuilder`
  (the `t` in migrate blocks -- string/text/integer/float/boolean/datetime
  columns with `default:`/`null:`, `timestamps`, `index`/`remove_index`,
  `rename`, `remove`, raw `execute`) and the per-table runner
  (`Funicular::DB.apply_local_migrations`): fresh and below-baseline
  tables rebuild from the baseline -- the newest `reset: true` block, or
  the first block; superseded pre-reset history may stay in the code and
  is never folded or applied -- upgrades apply exactly
  the missing blocks in one transaction (rolled back on failure; in
  development a failed upgrade auto-resets the table instead), applied
  versions live in the `funicular_meta` table, and a table newer than
  the declarations raises `Funicular::DB::SchemaTooNewError`. The column
  fold is validated before any DDL runs, so declarations SQLite would
  accept as plain DDL (renaming or removing the implicit `id`) are
  rejected while the database is still intact. Local
  models' `local_columns` now fold their migrate blocks (implicit
  `id INTEGER PRIMARY KEY` included), replacing the interim
  UnavailableError.
- The change-event bus (`mrblib/db.rb`): `Funicular::DB.subscribe`/
  `unsubscribe` per [database role, table], and the raw-SQL protocol
  `Funicular::DB.notify_changed(Model)` (or `(:local | :replica,
  table)`; ephemeral models raise NoTableError). Events fire
  post-commit only: inside a guarded transaction block they coalesce to
  one event per [role, table] and flush after COMMIT, or vanish with
  the rollback. Delivery is deferred to the NEXT tick (JS
  `setTimeout(0)` by default; the scheduler is pluggable and CRuby
  drains immediately, where no component can be mid-update), coalescing
  per [role, table] within the tick; an event raised by a subscriber
  belongs to the following tick -- never nested, never dropped -- and a
  raising subscriber is isolated. `Model.local_table_changed` now feeds
  this bus, so every framework write (local CRUD, delete_all, replica
  write-through) announces itself.
- The writer election (`mrblib/db.rb`, docs decision 14): one tab per
  namespace persists. `Funicular::DB.elect_writer` runs once at boot
  with Web Locks' `ifAvailable` -- granted makes the tab the
  `persistent_writer` (the lock is held by a promise resolved only at
  `release_writer_lock`, the terminal step-down seam), not granted
  makes it a `persistent_reader` for the life of the page (no
  promotion in v1; reload to write), and a missing or failing Web
  Locks API drops the page to `volatile` (everything works, nothing
  persists). `Funicular::DB.durability` reports the state; the JS shim
  accepts an injectable Locks API for tests.
- The persistence core (`mrblib/db.rb`, docs decisions 11/16):
  whole-database snapshots (serialize -> Base64) in Funicular's OWN
  IndexedDB store, opened with the in-memory fallback disabled --
  availability errors (private mode) classify as the `volatile` state,
  every other storage error stays loud for the boot to fail on.
  Auto-persist rides the post-commit change-event funnel with a
  per-role debounce (replica ~5 s, local ~500 ms; a rollback schedules
  nothing), `Funicular::DB.flush` snapshots immediately (writer only;
  `ReadOnlyTabError` on a reader, honest no-op on volatile), and a
  `visibilitychange` backstop persists when the tab hides. A persist
  landing while that database has an open transaction (a stale timer,
  the backstop, an in-block flush) refuses to serialize uncommitted
  pages and defers itself to the commit/rollback settle. Failures are
  never silent: always logged, plus `config.on_persist_error`.
  `Funicular::DB.configure` arrives with the persistence knobs
  (`replica_debounce_ms`/`local_debounce_ms`/
  `request_persistent_storage` -- `navigator.storage.persist()` is
  asked only when local data exists -- and the
  `on_persist_error`/`on_boot_error`/`on_session_change` hooks).
- `Funicular::DB.boot` (docs decision 19), the client-side boot that
  wires everything in order: page metadata -> namespace resolution
  (+ session epoch held for the HTTP layer) -> writer election ->
  snapshot store (availability errors -> volatile) -> the two
  `:memory:` connections -> local snapshot restore + migrations ->
  replica restore + schema-derived DDL -> guarded handles installed
  (`Funicular::DB.local`/`.replica`, and `Model.local_db`/`replica_db`
  now consult the boot; reader tabs get `PRAGMA query_only=ON` plus a
  read-only local proxy) -> `navigator.storage.persist()` when a
  local model exists -> the visibilitychange backstop. One-shot;
  raises `UnavailableError` under SSR. The handles gate on
  `boot_state == :ready`, not on their existence: mid-boot (another
  Task running during a boot await) and after a failed boot the
  database is equally unreachable -- and the raw-database paths that
  bypass the handles carry the gate too: `Model.reset_local` requires
  `:ready`, `wipe` allows `:ready` or `:failed` (wiping from
  `on_boot_error` is the official corrupt-snapshot recovery), and
  `persist_snapshot` -- the final persistence entry that flush and
  the debounce funnel through -- refuses during `:booting`, so a
  mid-boot flush cannot overwrite stored snapshots with unrestored
  databases. Any failure is decision 16's
  fail loud: `boot_state` becomes `:failed`, the handles are torn
  back out, the errors hit the console and `config.on_boot_error`,
  nothing mounts (wired with `Funicular.start` in a following
  change), and once the hook has had its recovery chance the writer
  lock is released -- a failed page must not deny the writer slot to
  every other tab. SchemaTooNew instead
  completes the boot LOCKED DOWN (docs decision 7): every model-level
  local operation raises `SchemaTooNewError`, raw SELECT export
  through `DB.local` survives, writes are refused by SQLite itself.
  `Model.reset_local` arrives with it: writer-only baseline rebuild of
  one client-only table that lifts the lockdown once the whole
  declared set passes again -- and the lift is provisional: a reset
  that fails mid-rebuild puts SQLite's own write refusal
  (`query_only`) back up before re-raising.
- The schema boot barrier and the start gate (docs decision 19,
  wiring half). `Funicular.load_schemas` is now a real barrier: every
  request settles its slot exactly once -- success, HTTP error, or a
  schema that arrived but cannot be applied -- so it always
  completes. All green boots the local database (declared models come
  from a new Model registry filled at subclass definition; namespace,
  epoch, and user-key metadata come from the include tag's
  HTML-escaped `data-funicular-*` attributes) and only then runs the
  completion block; any failure never invokes the block, reports
  through the console and `config.on_boot_error`, and marks the boot
  failed. `Funicular.start` gates on the boot before touching the
  DOM: replica apps boot inside the barrier, local-only apps boot
  right in start, and nothing mounts on top of a failed boot. An
  empty schema set with a schema-less replica model declared fails
  the boot loud instead of running on missing tables.
- The session-epoch terminal latch (docs decision 13, client half)
  and HTTP's exactly-once settle. Every `Funicular::HTTP` request now
  settles its callback exactly once: a rejected fetch (network
  failure, invalid URL) delivers a status-0 error response instead of
  hanging the schema barrier and every REST caller, and an exception
  out of the caller's own block never settles twice. When the page
  carried a session epoch, every response's `X-Funicular-Epoch` is
  checked -- a rotated value OR a missing header means this page
  belongs to a session that no longer exists: the response is
  discarded (the caller settles with an error, nothing is applied)
  and the page goes TERMINAL, irreversibly. From then on the page
  refuses to ISSUE requests as well -- every verb settles immediately
  with the same session-changed error before any fetch, since a
  request executed under the new session's cookies could mutate
  another user's data. A terminal writer steps
  down completely: pending persist timers are cancelled, the final
  persistence entry refuses forever, the writer lock frees the slot
  for a fresh tab -- but only after an in-flight snapshot write has
  landed, so a new writer can never race the old session's image --
  and both database handles become a non-persistent read view. The
  latch is independent of durability: `wipe` and `Model.reset_local`
  -- the raw paths that bypass the read-only proxies -- refuse on ANY
  terminated page, including a volatile one, which never steps down
  to reader. A mismatch landing MID-BOOT (the boot suspends at the
  writer election and at every storage read, with nothing to tear
  down yet) aborts the boot through the ordinary failure funnel,
  releasing a writer lock the election acquired after the
  termination; as defense in depth, handles installed on a terminal
  page come up read-only. `config.on_session_change` runs
  once (default: `location.reload()`). The schema barrier arms the
  page's epoch BEFORE its first request leaves, and the check itself
  latches lazily off the page otherwise -- pre-boot HTTP (an
  ephemeral model's REST call, a direct `HTTP.get` at app init) is
  covered too, not only traffic after `DB.boot`, which alone would
  latch too late. Pages without an epoch (no Rails integration yet)
  are unaffected.
- The Rails half of data isolation and the session epoch (docs
  decisions 12/13). `Funicular.configure` gains `application_id`
  (default `"funicular"`; give each app sharing an origin its own),
  `user_key` (a lambda receiving the controller and returning a
  stable identifier, nil when signed out), and `anonymous_only` (the
  explicit opt-out for apps without users) -- setting both is a
  configuration error raised straight from the initializer. The
  Railtie now stamps `X-Funicular-Epoch` on every response (emitted
  lowercase, as the Rack 3 spec requires; HTTP header names are
  case-insensitive on the wire): the epoch
  lives in the Rails session PER application_id
  (`session["funicular_epochs"]`) and rotates whenever the computed
  user key changes, so login, logout, and direct user switches all
  rotate it with no application code. Rotation runs in a controller
  around_action (the user_key lambda needs its controller) that
  stamps BEFORE the action and re-stamps in its ensure with the
  post-action identity -- the login/logout actions flip the identity
  mid-request, and their own response must already carry the rotated
  epoch. The header itself is written by a Rack middleware sitting
  ABOVE ActionDispatch's exception renderer: a controller-set header
  dies with the controller's response when the action raises, and a
  header-less 500 would read as an epoch mismatch client-side,
  terminating a healthy page over a mere server error. Both the
  concern and the include-tag helper read the session through
  `request.session`, never the controller/view `session` accessor: an
  application action named "session" shadows that accessor, and
  calling it would invoke the action itself. Session-less
  Rails API apps stay unbroken: a disabled session leaves the epoch
  feature off (no cookie identity exists to protect) instead of
  raising on every action. `picoruby_include_tag` embeds
  the namespace + epoch metadata as HTML-escaped `data-funicular-*`
  attributes on the bootstrap script tag -- exactly the contract
  `DB.read_page_metadata` reads client-side -- with the user-key
  attribute omitted for signed-out visitors and the epoch drawn from
  the same session entry the response header uses; the user-key
  attribute and the epoch identity come from ONE resolver evaluation,
  so a racy `current_user` cannot embed one user's namespace with
  another user's epoch. A `user_key` that resolves to an empty string
  fails loud server-side.
- `Funicular::DB.wipe` and the mutation generation (docs decision 17):
  one call drops every table in both databases of the current
  namespace, deletes its two snapshot keys, rebuilds the replica DDL +
  fingerprint and the local migration state from scratch, and notifies
  watchers only once the tables are queryable again AND the stale
  snapshots are really gone (components re-render onto empty tables,
  never onto missing ones; a failing snapshot delete raises out of
  wipe before any watcher is told). Writer-only
  (`ReadOnlyTabError` on a reader; fine on volatile, where there are
  no snapshots to delete). The wipe is safe mid-flight: it advances
  the mutation generation FIRST, so REST responses issued before it
  are discarded -- the callback gets `(nil, Funicular::DB::Error)`
  instead of resurrecting the previous session's rows -- pending
  persistence timers are cancelled, and an in-progress snapshot
  cannot overwrite the cleared state. While either database has an
  open transaction, wipe refuses loudly BEFORE any side effect: the
  rebuild would otherwise nest into (or be rolled back with) that
  transaction. The check cannot be raced, either: wipe never suspends
  its Task between the check and the end of the rebuild -- the
  snapshot deletes, the only awaiting operations, come last.
- The reactivity layer on top of the bus: `Component#watch(:key)` binds
  a state key to a `storage :local`/`.local` Relation -- the block runs
  once, materializes into `state[:key]`, and re-runs (re-subscribing,
  so branchy blocks may switch relations) after every change event on
  the relation's table; anything that is not a Relation raises, pointing
  at `Model.on_change`/`off_change`, the public primitive for hashes,
  counts, and raw-SQL-derived state. Watch subscriptions die with the
  component even when a lifecycle hook raises.
- The guarded database handles (`mrblib/db.rb`,
  `Funicular::DB::GuardedDatabase`/`GuardedStatement`/
  `GuardedResultSet`): the proxies `Funicular::DB.local`/`.replica`
  will hand out instead of raw connections. The allowlist is closed --
  persist/close/serialize/deserialize/backup do not exist in any state,
  `transaction` yields the proxy itself, and `query` returns a wrapped
  result set. Read-only handles enforce at EVERY execution entry
  (execute, step, ResultSet next/reset) via `Statement#readonly?` (a
  write prepared while writable is still refused after the handle went
  read-only, one-way), raising
  `Funicular::DB::ReadOnlyTabError`; ATTACH/DETACH and
  `PRAGMA query_only` are rejected in every state, comment prefixes
  included, while read pragmas stay available.
- The namespace identity (`mrblib/db.rb`): a typed, versioned tuple
  (`["v1", app, "anonymous"]` / `["v1", app, "user", key]`) encoded as
  canonical JSON, which every durable name -- the two snapshot keys and
  the Web Lock name -- derives from. Structure, not delimiters,
  separates the fields, so a user_key of "anonymous" or one containing
  separators cannot collide. `resolve_namespace` enforces the
  declaration rules client-side (`Funicular::DB::ConfigError`):
  user_key and anonymous_only are mutually exclusive, and every opted-in
  application requires a user_key unless anonymous_only explicitly accepts
  one shared anonymous namespace.
- REST is wired to the local database layer: response values decode
  through the shared codec when instances initialize and when `update`
  applies the server row (ISO 8601 strings become `Time`, 1/0 become
  booleans -- `Post.all` and `Post.local.find` now return the same Ruby
  types), and every successful REST call mirrors its result into the
  replica through the single apply entry point BEFORE user callbacks
  run (`all`/`find`/`create` upsert, `update` upserts the applied
  server row, `destroy` deletes). Write-through stays inert until
  `Funicular::DB.boot` installs the replica handle, so REST keeps
  working standalone.
- The replica-table plumbing (`mrblib/db.rb`): CREATE TABLE derived from
  the server schema (id type follows the server -- INTEGER or TEXT; a
  schema without id raises pointing at `storage :ephemeral`; binary
  attributes never reach the replica), the canonical-JSON schema
  fingerprint stored in `funicular_meta` (string equality; a mismatch
  drops and recreates ALL replica tables empty, refilled by the app's
  next explicit fetch), and the single write-through entry points
  `replica_upsert` (whole-row INSERT OR REPLACE through the codec) and
  `replica_delete` (RETURNING-based), both firing the model's change
  hook. Boot wiring and the REST call sites arrive next.
- Local CRUD and the bare-class alias on `storage :local` models:
  synchronous, validated `create` (id from the inserted row; omitted
  attributes take the SQL DEFAULT while an explicit nil binds NULL; the
  row is read back, so defaults and codec normalization land in the
  instance; auto `created_at`/`updated_at`), `#update`
  (true/false; an update with no actual changes is a no-op that does
  not touch `updated_at`), `#destroy`, `#reload`, `#new_record?`;
  `Draft.all` is the whole-table Relation (blocks and params raise --
  there is no REST side), and `where`/`order`/`limit`/`offset`/`count`/
  `first`/`exists?`/`find_by`/`delete_all` hang off the bare class,
  which on other storage kinds points you at `.local`. All local writes
  fire the `local_table_changed` hook and let SQLite constraint
  violations escape as `SQLite3::Exception`. `Model.create` now also
  accepts bare keywords (`Draft.create(title: "x")`) on every storage
  kind.

### Changed (BREAKING)

- Every `Funicular::Model` REST callback is now uniformly
  `(result, error)`: on success `result` is the payload (`all` -> array,
  `find`/`create` -> instance, `update` -> the applied instance, `destroy`
  -> `true`) and `error` is nil; on failure `result` is nil. `update` and
  `destroy` used to yield boolean-first `(true/false, data_or_error)`;
  callsites reading the first argument as a boolean must be updated.
  `update` with nothing to send (no changes, or binary-only changes) now
  reports a successful no-op instead of silently not calling the block.

### Fixed

- `Model#initialize` uses key-presence lookups instead of `||`, so a
  string-keyed `false` (boolean columns) no longer collapses to nil.

- Dev-mode SSR reloads edited component sources instead of caching them
  per process (the railtie enables it in development): SSR markup no
  longer goes stale behind the middleware's recompiled app.mrb until a
  server restart. Concurrent renders serialize the reload, and a file
  vanishing mid-edit does not break the mtime check.

- Event-handler and HTTP-callback exceptions name the component and
  handler on the console before re-raising, instead of an anonymous
  "Callback <id>" line -- or, for HTTP callbacks, nothing at all.

- `Schema.build` skips validator introspection for `readonly: true`
  attributes: server-managed columns no longer fail client-side
  validation against values the client never edits.

- `Schema::RegexpTranslator` unescapes Ruby's `\#` identity escape, which
  survives in `Regexp#source` but is rejected by the JS RegExp engine under
  the `u` flag (`URI::MailTo::EMAIL_REGEXP` is the common casualty: one such
  validator used to fail the whole client boot).

- `Schema.serialize` now carries `allow_nil` / `allow_blank` through to the
  client -- including kinds that serialize to a bare `true`, such as
  `presence` and unconstrained `numericality`, which upgrade to a Hash --
  so a validator on an optional attribute no longer rejects the nil or
  blank value the server accepts.

- A schema `format` regex the client runtime cannot compile downgrades to a
  console warning and drops that one validator instead of failing the whole
  schema load.

- `FileUpload.upload_with_formdata` attaches the CSRF token from the
  page's meta tag (Rails forgery protection rejected every upload) and
  accepts a `method:` keyword instead of hard-coding PATCH.

### Removed

- The IndexedDB-backed HTTP response cache (`Funicular::HTTP` `cache:`
  option, `cache_purge`, `cache_clear`). It was dead code -- no caller
  anywhere passed `cache:` -- and the local database layer is this
  release's answer to caching. Structured data belongs in replica tables,
  not keyed response bodies.

## [0.4.0] - 2026-07-23

### Added

- 0.4.0 bareword component DSL: `render` (zero-arity) runs with `self` as
  the component, so HTML tags, `component`, `form_for`, `link_to`,
  `button_to`, `suspense`, `state`, `props`, `styles`, `resources`, and
  `routes` are all called bareword, without the 0.3.0 `h.` receiver.
- DSL collision detection: tag and helper names are reserved inside
  component classes. Defining one raises `Funicular::DSLCollisionError` at
  class-definition time (`method_added`) or at first mount
  (`validate_dsl_conflicts!`, covering `attr_*` on mruby and included
  modules). `allow_dsl_override :name` opts out per class; the shadowed
  element stays reachable via `tag(:name, ...)`.
- Bareword style definitions: the class-level `styles do ... end` block
  runs on a `BasicObject` cleanroom builder, so any name (including
  `display`, `hash`, ...) defines a style identically on mruby and CRuby.
  The explicit `styles { |css| css.define(...) }` form remains for
  computed values.
- Generated style accessors: each declared style name becomes a real
  method on a per-component accessor, e.g. `styles.button(:disabled)`;
  the `styles[:name, variant]` form is kept.

### Breaking Changes

- **0.4.0 is a breaking DSL change against 0.3.0. Components written for
  0.3.0 migrate mechanically: delete the `render(h)` parameter, drop the
  `h.` receivers, convert `css.define :name, "..."` to bareword
  `name "..."`, and `h.styles[:name, variant]` to
  `styles.name(variant)`.**
- `p` inside a component builds a `<p>` element. Debug with
  `puts x.inspect`; a non-Hash argument to any tag raises `ArgumentError`
  with a hint.
- A local variable named after a tag shadows the zero-paren call form
  (plain Ruby scoping); write `option()` or rename the local.
- Tag and helper names (RESERVED_DSL) can no longer be defined as
  component methods without `allow_dsl_override`.
- Style lookups of unknown names raise (`NoMethodError` for
  `styles.typo`, `ArgumentError` for `styles[:typo]`) instead of
  silently returning an empty class string. Style definition values are
  validated (String / Hash / keyword options; unknown option keys raise).
- Tag helpers called while the component is not rendering raise
  `Funicular::RenderContextError` instead of being silently dropped.
- `ErrorBoundary` `fallback:`/`error:` procs keep an explicit view
  context (`->(h, error) { h.div { ... } }`): they are created in the
  parent's scope but run during the boundary's render, so barewords
  cannot work there by design.
- `Component#render_suspense` no longer takes a view context; suspense
  `fallback:`/`error:`/content procs run bareword in their own component
  (`fallback: -> { div { "Loading" } }`).

### Changed

- Requires picoruby-wasm with `JS::Object < BasicObject` (picoruby
  9e69333f): Kernel names (`hash`, `send`, `open`, ...) no longer shadow
  JS property access, and unknown `?`/`!` methods on JS values raise.

## [0.3.0] - 2026-07-13

### Added

- 0.3.0 rendering architecture: `render(h)` now receives a `ViewContext`
  facade for elements, components, forms, styles, resources, and routes.
- Per-app `Runtime` context for route helpers and renderer/serializer
  propagation, enabling isolated route helper sets across multiple apps.

### Breaking Changes

- **0.3.0 is a deliberate breaking DSL redesign. Existing Funicular
  components written for 0.2.x require source changes.**
- Component render methods must now accept a view context:
  `def render(h)`. The former implicit component-level DSL methods for HTML
  tags, `component`, `form_for`, `link_to`, `button_to`, `suspense`, styles,
  resources, and route helpers have been removed.
- HTML and framework helpers are now called through `h`, for example
  `h.div`, `h.component(...)`, `h.form_for(...)`, `h.link_to(...)`,
  `h.suspense(...)`, `h.styles[...]`, `h.resources[...]`, and `h.routes`.
- Component state reads are explicit: use `state[:key]`, `state.fetch(:key)`,
  or `h.state[:key]`. The old `state.key_name` method-style access has been
  removed.
- Style definitions are explicit: use `styles { |css| css.define(...) }`.
  The old dynamic style definition DSL has been removed.
- Component children are stored as `VDOM::Component#children`. The old
  `children_block` prop path has been removed and no compatibility shim is
  provided.
- Route helpers are scoped by `Funicular::Runtime`; global
  `Funicular::RouteHelpers` injection has been removed. Code that depends on
  route helpers should use `h.routes`.
- `FormBuilder`, `ErrorBoundary`, SSR, hydration, renderer, patcher, and HTML
  serialization now operate through the same `ViewContext` / `Runtime`
  architecture.

### Changed

- Since mruby-compiler-prism, which used to be mruby-compiler2 producing
  picorbc, has become the default compiler for mruby, we changed the name
  from picorbc to mrbc.

### Fixed

- Harden VDOM rendering against HTML and script injection in both SSR and
  browser rendering: validate tag and attribute names, reject `script`
  elements, and consistently block case-obfuscated event handlers, `srcdoc`,
  and unsafe URL schemes including control-character variants.

## [0.2.1] - 2026-06-15

### Added

- **Funicular::Component**: Add `name` field to form to find state changed.

## [0.2.0] - 2026-06-11

### Added

- **Funicular::Store DSL**: Declarative client-side stores backed by
  IndexedDB. Subclass `Funicular::Store::Singleton` (one value per scope)
  or `Funicular::Store::Collection` (ordered list per scope) and use
  class-level DSL (`database`, `scope`, `limit`, `key`, `expires_in`,
  `cleared_on`, `subscribes_to`) to wire up persistence, TTL, event-based
  clearing, and ActionCable integration.
- `Funicular::Store.dispatch(:event)` for coordinated store clearing
  (e.g., logout wipes all stores registered with `cleared_on :logout`)
- `subscribes_to` DSL for embedding Cable message handling directly in
  store classes; scopes gain `subscribe!` / `unsubscribe!` / `subscribed?`
- Lazy KVS initialization: stores open IndexedDB on first access, removing
  the need for explicit `init!` calls in application initializers
- `Funicular::Store::Scope#on_change` / `off_change` for reactive UI
  updates when store data changes

### Changed

- `Funicular::Cable::Consumer` now automatically resubscribes all active
  subscriptions after WebSocket reconnect (`resubscribe_all`)

## [0.1.0] - 2026-04-20

### Added

- Consolidated with picoruby-funicular: merged the full PicoRuby frontend
  framework into this gem, including Component, Cable, VDOM, Router,
  FormBuilder, Model, HTTP, FileUpload, ErrorBoundary, Styles, Differ,
  Patcher, Debug, and EnvironmentInquirer, along with RBS signatures and
  comprehensive test suite
- Bundle PicoRuby.wasm and picorbc WASM artifacts into the gem via a
  `rake copy_wasm` task; artifacts are vendored at build time so no
  runtime npm lookup is required
- `Funicular::Configuration` with per-environment PicoRuby.wasm source
  selection (`:local_debug`, `:local_dist`, `:cdn`) and optional
  `cdn_version` override
- `picoruby_include_tag` view helper (auto-registered via Railtie) that
  serves the appropriate PicoRuby.wasm build per environment
- `funicular:install:wasm` rake sub-task to copy dist/debug WASM builds
  into `public/picoruby/`
- Rails Asset Pipeline integration: Rack middleware, compiler, and
  `funicular:compile` / `funicular:install` rake tasks
- `funicular routes` CLI command and `Funicular::RouteParser` to inspect
  Rails routes from the command line
- Component Debug Highlighter: CSS/JS assets (`funicular_debug.css`,
  `funicular_debug.js`) that highlight the selected component in the
  browser
- `ENV['FUNICULAR_ENV']` is now set from `Rails.env` in generated
  `application.rb`

### Changed

- picorbc is now resolved from a vendored WASM artifact; removed
  npm-based picorbc lookup and all `PICORBC_VERSION` environment variable
  logic
- Upgraded picorbc to the latest version
- Switched test framework from test/unit to minitest

### Fixed

- Asset pipeline: middleware now detects whether `app.mrb` has actually
  changed before recompiling, preventing unnecessary rebuilds
- XSS vulnerabilities in VDOM attribute handling: expanded
  `URL_ATTRIBUTES` constant, applied case-insensitive `javascript:` URI
  blocking, and added the same URL validation to `Patcher#update_props`
  and `Patcher#create_element`
- XSS vulnerability in Debug module: replaced manual JSON string
  concatenation with `JSON.generate` to eliminate escaping gaps
- `funicular:compile` rake task
- `funicular:install` rake task
- Rack middleware
- RBS type signatures

### Removed

- Debugger Chrome extension (`debugger/` directory)
- `.ruby-version` file

## [0.0.1] - 2025-11-27

- Initial release
