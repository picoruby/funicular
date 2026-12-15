# The replica: design rules

Read this document before you change the replica code. Read it before you
answer a bug report about the replica too.

The document does not tell how the code works. `local_database.md` and
`architecture.md` do that. This document tells which lines the code must not
cross, and why. A fix that crosses one of these lines is not a fix. It moves
the bug to a place where it is harder to see.

## What the replica is

The replica is a disposable copy of rows that the server sent. It has two
jobs:

- It gives the first paint before the server answers.
- It answers local queries (`Model.local`, `watch`) without the network.

The server is the only source of truth. The replica is never the truth, and
it is never the only place of a datum. The framework can drop the replica at
any moment, and the app loses nothing but one fast first paint.

Hold on to this sentence. Most wrong fixes start when someone treats the
replica as data that must be saved.

## The invariant

> The replica holds the rows that the last response of each fetched path
> listed, plus the rows of writes that no path lists.

A row leaves the replica when the last path that listed it does not list it
in a new response. A row that no path lists stays until a 404, a 410 or a
`destroy` removes it.

A state of the replica that breaks this sentence after a fetch is a
framework bug. A state that agrees with this sentence is not a framework
bug, although the page can show old data (see "The stale window").

## The one mechanism

The replica and the server diverge for many reasons:

- Another user or a job changed a row.
- The browser crashed before a snapshot.
- The tab is a reader, and it does not save.
- The snapshot is of an older release.
- The user was away for a week.

The framework does not tell these cases apart. Each of them is the same
thing: **a replica that is older than the server**. One mechanism repairs
all of them: the app fetches a path, and the response of that path replaces
what the replica knew about that path.

This is the center of the design. There is no second mechanism, and a change
must not add one. A new cause of divergence must reduce to "an older
replica". If it does not, the change is wrong.

## The lines

Each rule has its reason. When a bug report seems to need an exception,
read the reason first.

### 1. The framework does not issue an HTTP request on its own

Only the code of the app fetches. The replica changes when the app calls
`all`, `find`, `reload`, `create`, `update`, `destroy` or `absorb`.

Reason: a request that the app did not ask for has no owner. Nobody handles
its error, its timing or its cost. A page that is stale because the app did
not fetch is a page that the app can fix in one line.

A future `refresh` policy can change who fetches. It must be an explicit
declaration of the app, never a default.

### 2. No datum lives only in the replica

A datum that the server cannot send again does not belong in the replica.
It belongs in a `storage :local` model, which has the opposite rules: the
framework never drops it and fails loudly.

Reason: every other rule in this document drops replica data freely. That is
safe only while this rule holds.

### 3. No recovery protocol

The replica has none of these, and it must not get one:

- A journal or a write-ahead log.
- An outbox of writes that the server did not confirm.
- A tombstone for a deleted row.
- A flag that says "the last session crashed".
- A repair step at boot.

Reason: a recovery protocol has states, and a crash can happen in each of
them. The protocol then needs its own recovery. A replica that is only
"older" has no such states. A crash, at any instant, leaves a snapshot that
is whole and that the next fetch brings up to date.

A bug report that says "after a crash the page showed X" has one question:
did the page converge after the fetch of that path? If it did, the design
worked.

### 4. A delete is safe. A row that should not be there is not

When the code is in doubt, it drops: a row, an `ETag` entry, a list entry,
or the whole replica. It never keeps a doubtful row, and it never invents
one.

Reason: the cost of a wrong delete is one fetch. The framework sends a GET
without the condition when a row of a 304 is missing. The cost of a wrong
row is a page that shows a thing that does not exist, with no way for the
user to remove it.

This rule decides most design questions in this area. Do not add a
safeguard that keeps rows "to be safe". Keeping is the unsafe direction.

### 5. A 304 answers only with what its path sent

An `ETag` entry is valid only while the rows under it hold the values of
that response. A write that replaces a value of a row ends every `ETag`
entry of the table. The next GET of each path is unconditional.

Reason: the replica trusts a 304 completely. A 304 that answers with a
value from another response shows data that the server never sent for that
path, and no later 304 corrects it.

The same rule binds the server of the app: its `ETag` must cover every
source of the response. The framework cannot check that. `config.replica_version`
is the remedy after such a mistake.

### 6. One response is one transaction and one change event

The upsert of the rows, the new list of the path and the delete of the rows
that left are one transaction. A `watch` sees the state before or the state
after, never a state between.

Reason: a half-applied response is a state that no server response
describes. A snapshot of it would break the invariant after a restore.

### 7. A replica problem does not touch the local database, and does not fail the boot

A replica snapshot that the boot cannot use is dropped, and the page starts
with an empty replica. A local snapshot that the boot cannot use fails the
boot loudly, and nothing drops it without a decision of the app.

Reason: the two databases have opposite values. The replica is worth one
fetch. The local database can hold the only copy of the work of a user. A
code path that handles both in the same way is wrong for one of them.

Never make a replica fix that calls `wipe`, and never let a failure of the
replica reach the local snapshot.

### 8. One writer, no promotion, and a reader does not save

One tab of a namespace saves snapshots. Every other tab is a reader for the
life of its page. A reader restores, fetches and shows, and it does not
save. When the writer closes, a reader stays a reader until a reload.

Reason: two tabs that save the same snapshot overwrite each other without a
word. A promotion in the middle of a page life needs a handover of state
between tabs, which is a protocol (see rule 3). A reader that loses its
replica changes loses nothing: the next boot fetches again.

"The second tab does not keep its changes" is this rule, not a bug.

### 9. A snapshot is the whole database, in one put

The framework saves the whole replica database as one value. It does not
save a part, a diff or a page.

Reason: one put is one IndexedDB transaction. The store holds the snapshot
before or the snapshot after. A partial save can leave rows and list entries
that do not agree, and that breaks the invariant with no fetch that repairs
it. The measured cost is small: about 20 ms for 30,000 rows (10 MB).

Losing the last seconds before a crash is accepted. Do not shorten the
debounce to "lose less". Nothing of value is lost.

### 10. The framework does not migrate a replica

When a release changes how the replica keeps its rows, raise
`DB::REPLICA_FORMAT`. The boot then drops and rebuilds the replica. When the
app changes the meaning of its rows, the app changes `config.replica_version`.
Neither of them converts old rows.

Reason: a migration must be correct for every old state in every browser,
and a mistake stays in the field. A rebuild is always correct, and its cost
is one empty first paint.

### 11. A degraded replica says so

A page that cannot persist, or that dropped its snapshot, prints one line in
the console.

Reason: a page looks the same with a replica and without one, because the
fetch fills the list a moment later. A replica that does not work at all
passes a manual test. In December 2026, three test scenarios "passed" on a
page that ran `volatile` the whole time, because plain HTTP on a LAN address
is not a secure context. Silence here costs days.

## The stale window

Between the first paint and the answer of the server, the page shows the
replica. In that window the page can show a row that the server deleted, and
the user can click it.

The framework cannot close this window. The window is the feature: the first
paint is fast because it does not wait for the server. An app that must
never show an old row must not paint from the replica.

The app owns the window:

- It fetches the path when the page mounts.
- After the answer, it reconciles what the user selected with what the
  server sent.

`ChatComponent#reconcile_current_channel` in funicular-demo is the example.

## What the app owns

These are not framework bugs. The documents for app developers must say
them clearly, and a bug report about them gets a documentation answer.

- The app did not fetch a path, and its rows are old.
- The `ETag` of the server does not cover every source of the response.
- The user acted on a row in the stale window.
- A path that the app does not fetch again keeps its rows (an old page of a
  list, the comments of a post that nobody opens).
- A row of `update`, or of `absorb` without params, is in no list.
- One response has thousands of rows, and the page stops while they land.
- The page is not a secure context, so nothing persists.

`config.replica_version` clears the accumulated cases for all clients.

## How to read a bug report

Ask these questions in this order. Stop at the first "no".

1. **Does the page persist?** `window.isSecureContext` must be `true`. If
   not, the report is about a page without a replica. Ask also if the tab
   is the writer or a reader: a reader does not save (rule 8).
2. **Did the app fetch the path?** Look at the Network tab with "Disable
   cache" selected. The HTTP cache of the browser shows a 304 of its own.
3. **Was the answer of the server correct?** A 304 for a changed resource is
   a server `ETag` bug. A 200 with wrong rows is a server bug.
4. **Does the replica agree with the invariant after that fetch?** If a row
   stays that the path listed before and does not list now, and no other
   path lists it, this is a framework bug.
5. **Does the page show the replica?** If the replica is right and the page
   is wrong, look at the `watch` of the component and at the state that the
   component keeps outside the `watch`.

A report that survives question 4 is the rare one. It needs a failing test
of `replica_apply_fetch`, `replica_path_gone` or `replica_join_listing`
before any change.

## Requests to refuse

These requests come back. Each one crosses a line above.

| Request | Line | Answer |
|---|---|---|
| Keep the row until the server confirms the delete | 3, 4 | The next fetch removes it. An outbox is a recovery protocol. |
| Remember deleted ids so that they do not come back | 3 | A tombstone needs an expiry, and then a sync of tombstones. The list of the path already does this. |
| Let a reader tab save, or promote it | 8 | Reload the tab. |
| Save more often, or save a diff | 9 | Nothing of value is lost in a crash. |
| Convert old rows after an upgrade | 10 | Raise the format. The replica rebuilds. |
| Expire rows by age | 2, 4 | Age says nothing about the server. Use `replica_version`, or fetch the path. |
| Do not show old rows at the first paint | The stale window | Do not paint from the replica on that page. |
| Fetch in the background to keep the replica fresh | 1 | The app fetches. A future `refresh` policy is an explicit declaration. |
| Write to the replica when the server cannot be reached | 2 | That datum is local. Use `storage :local`, and send it later in app code. |

## Before you change this area

- Name the rule that the change serves, or the rule that it must not break.
- Write the failing test first. The tests of this area are
  `test/rest_write_through_test.rb`, `test/replica_schema_test.rb` and
  `test/boot_test.rb`.
- Check the change in a real browser, on `localhost` or HTTPS, with a slow
  action. See "Checking the replica in the browser" on picoruby.org. The
  tests run under Node with a fake IndexedDB, and they cannot see a page that
  does not persist.
- If the change needs a new state that a crash can interrupt, stop. Find the
  way that reduces the case to "an older replica".

## What is verified

On Chrome for desktop, in December 2026, by hand:

- The first paint from the replica.
- A row that the server deleted, in three cases: in the list, named by the
  URL, and clicked in the stale window.
- Two tabs: a reader does not save, a reader is not promoted, and a new tab
  takes the writer role.
- A crash before the replica snapshot, and a crash after a local write.
- `config.replica_version`.

Not verified:

- Safari and Firefox.
- Mobile browsers.
- A crash in the middle of an IndexedDB put.

A report from one of these environments can be a real finding. Reproduce it
there before you reason from the Chrome results.
