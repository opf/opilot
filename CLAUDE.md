# CLAUDE.md

Guidance for Claude Code (claude.ai/code) working in this repository.

## What This Project Is

`openproject-opilot` is an AI agent that plans fixes for OpenProject work
packages, implements them in isolated git clones, and opens draft PRs.

A fix can land in **one or more product repos**, defined in `repos.json` (`name`,
`upstream`, `base`, optional `shared_repo_path`, `description`, plus a top-level
`summary`). the LLM sees the registry while planning and declares the targets on the
plan's first line — `REPOS: <name>[@<base>][, <name>…]` — which
`Helpers#record_chosen_repos` stores in `target_repos.json`, with any `@<base>`
override (e.g. `openproject@release/17.6`) in `target_base.json`. The fix branch is
both cut from and PR'd against that base (`ItemState#base_for`).

Each repo is a standalone clone at `.opilot/repos/<name>`, mounted into the harness
container at `/repos/<name>`; the runner ships an independent branch + PR to each
repo that actually changed (`OPilot::Registry`/`OPilot::Repo`). `OP_REPO_PATH`
seeds *only* the openproject clone from a local checkout (a wrong path falls back to
a fresh clone).

## Modes

Agent loops: `./opilot agent` (both, plus Matrix when configured), `agent op`,
`agent gh`, `agent matrix`. The loops are called op-agent and gh-agent below;
those are no longer command names.

**Only one agent runs at a time**, whichever loops it starts. A second one is
refused by name and pid (`.opilot/agent.lock/pid`). Two agents on one `.opilot`
answer every trigger twice: `last_acted_comment_at` is written only *after* a
handler finishes, so a second poller inside that window — up to a minute for a
chat answer — reads the same comment as unacted and runs it again. `agent op`
and `agent gh` exclude each other for the same reason `CombinedAgent` is
single-threaded: both drive the same clones.

The lock lives in **`./opilot`, the launcher**, not in the runner. It holds the
host pid, which is the one an operator kills, and a container cannot test
whether another container's process is alive. `mkdir` is the atomic
test-and-set; a lock whose owner is gone is taken over rather than reported, so
a killed agent needs no cleanup. Starting the runner directly
(`docker compose run … bin/opilot agent`) bypasses it — the accepted gap, since
every documented path goes through the script.

### op-agent

Polls work packages, driven by `@opilot` comments. There are three command words —
**`@opilot build`** (alias `fix`), **`@opilot create wp`** (long form
`create work package`) and **`@opilot health`** (see "Health check" below); every
other word is chat, and the answer names the real command. `create`
without the noun is chat as well: alone it could mean a branch, a PR or a comment,
and the noun is what makes it one operation.

**Discovery is server-side comment search, not project scanning.** Each tick,
`OpenProject::Pull#poll_intents` asks OpenProject's own `comment` filter (`~`, "contains") for
work packages whose comments mention opilot — keyed on the bot's own OpenProject
display name, fetched dynamically from `/users/me` (`OpenProject::Pull#mention_filter_json`),
never hardcoded. There is no project scope in this query at all: the API token's
own project access is the trust boundary instead, so op-agent needs no
project-picker setup. This is a **hard dependency** — a failed identity lookup
(`OpenProject::Pull#ensure_bot_identity!`) raises before the loop starts (`OpenProject::Agent#setup`, so it
fails loudly once rather than being silently retried forever by `guarded_tick`)
and again at the top of every `poll_intents` call.

OpenProject's `contains` filter takes only one value and ANDs its
whitespace-split tokens — there is no way to OR in a second literal term in the
same query — so the search is deliberately the bot's one real display name
rather than also trying to match literal `"@opilot"`/`"@chomper"` text. The
accepted narrowing: plain text typed without using the mention picker (so it
never contains the bot's actual display name) is no longer a recognized
trigger — the mention picker is the real-world path.

**Once a prototype exists, the work package is done.** `#handle_ship` answers a
shipped WP with the PR link and spends no LLM call: code review belongs on the
pull request, where gh-agent reads comments and pushes changes, and two tracks for
one fix would split the record of it. Planning again would also rewrite `plan.md`
while the PR keeps linking the gist of the plan as it was.

**A plan on file with no new direction is built, not rewritten.** That is the only
way to get a prototype of the exact plan a human has read.

**`ship` always names the approach before it writes code.** The writer opens
every invited plan call with a third first-line sentinel beside `NEEDS_INFO`
and `REPOS:` — `OPTIONS`, then one pipe-delimited line per approach
(`Prompts::Planner::OPTIONS_CONTRACT`). Most tickets have exactly one sensible approach:
the writer names it in a single option line, then continues straight into the
plan in the *same* response, so a one-shape ticket still costs exactly one
plan call — just with a stated approach instead of a silent one.
`OpenProject::Agent#produce_plan` reads that as a single named approach, saves the plan
(header stripped), posts "This is a straightforward problem, so I will now
implement the following approach: `<title>` — `<summary>`", and ships
immediately — no reply required. A fix with more than one defensible shape is
answered instead with 2–3 numbered options, one sentence each, and nothing
else happens until someone replies `@opilot build <n>`; the writer stops right
after naming them, so no plan is attached to wait on. `#post_options` composes
that comment in Ruby (the writer supplies only title and sentence, so the
wording, numbering and reply instructions cannot drift). The sentinel is
honoured even when options were *not* invited, so an uninvited block is never
shipped as a plan; an unusable answer (no plan attached, and not a real
multi-option list either) buys one retry for a plan, then `:failed`. Naming an
approach is skipped only when something has already settled it: a saved plan,
a chosen option, or free-text direction.
A **leading** number selects, and words after it ride along as direction
(`Helpers.option_choice`/`#option_focus_text`, shared with the terminal), so
"2 but keep the toast" neither loses the option nor loses the sentence. The repo/size
line is labelled an **estimate**, because the plan's own `REPOS` line decides where
the fix lands; the chosen option's repos are passed into the plan call as the expected
targets so the two rarely disagree.

Selecting is allowlist-gated like any comment trigger, which the offer says out
loud when `OPILOT_ALLOWED_OP_USER_IDS` is set. A rejected trigger is no longer
silent: `OpenProject::Pull#note_refused_trigger` answers the commenter **once per WP**
(`refusal_noted_at`), because opilot offers options to anyone who can comment while
only allowlisted users may choose one, and because a reply is the one thing an
unlisted user can make opilot do — a per-comment answer would let anyone fill the
activity tab.

Planning or chatting also pulls in the WP's **related** WPs (relations plus
parent/children), each cached as its own `item.json` with a `related.json` index the
prompts reference. `dev build`/`commit`/`plan` share this.

**When the OpenProject MCP tools are live, they come first** (`Helpers#op_mcp_live?`).
"Live" means the flag is on AND the instance lists every tool the prompts name
(`Helpers::OP_MCP_NAMED`), asked once per process (`Helpers.op_mcp_check`). Then plan
and chat write a **light** `related.json` — ids, relations and link titles from the two
reads already made, with no mirror per related WP — and `op_query_line` tells the model
to read anything outside the trigger work package with the tools. The trigger work
package's own `item.json` stays the source: the tools return no pictures, no field
history and no internal flag. Three callers keep the full mirror: `create wp` (its
role has no MCP), `health` (its Ruby facts read the statuses) and **Matrix room chat**
(`ROOM_AUDIENCE` reads the internal flag of a mirrored comment, and nobody has checked
that the comment tool returns it). The grant still follows the flag alone, so a tool
that is missing costs nothing. Not live, the prompts do not name the tools at all.

### gh-agent

Polls two sources each tick. Both watch the thread and inline review comments, are
gated by the GitHub-login allowlist, and never merge. Shared caching and
mention-matching live in `GitHub::PrCache`.

**OPilot's own PRs** (`GitHub::Pull`, those with a `repos/<name>/pr_url.txt`) — always
reply, code if asked, pushing to the fork. **One GraphQL query a tick lists every open PR
the bot authored** (`Clients::GitHub#open_prs`, `viewer.pullRequests`): a PR whose
`updatedAt` and head SHA match its `pr.json` costs no REST call, so a quiet tick
costs one request however many PRs are open. A changed PR costs only its three
comment lists: the query also carries the title, body and head that
`fetch_pr_content` used to read from a PR `GET`. Not the search API, which lags and
may not index a PR inside a fork. A PR missing from the list is confirmed closed
by a `GET` before `pr_done` is set, and a failed query falls back to one `GET` per
PR. The list also matches the cached `pr.json` URL, because a renamed bot account
leaves the old name in `pr_url.txt`. The same query reduces the head commit's
check counts to one CI state: while checks run and none failed, `check_runs` is
not called; any other answer reads the check runs as before, since the counts
include `OPILOT_CI_IGNORE_CHECKS`. **A reply can replace the PR title and description.** The
reply and refresh prompts (`Prompts::PR_EDIT_CONTRACT`) offer a `TITLE:` line and a `BEGIN
DESCRIPTION` … `END DESCRIPTION` block before `REPLY:`; `Helpers.split_title` and
`.split_description` read them, and `GitHub::Publish#apply_pr_edits` sends both in one
edit. The title keeps the current `[label]` prefix; the body keeps the current banner
fence and plan link, with the new text under them. The model never writes the fence: a
body with no fence (`opilot` or the legacy `chomper`) is not replaced, and a
block with no `END` line changes nothing. A failure is stated in the reply, so the
reply never claims an edit that did not happen. `pr.json` carries the current
`body` for the model to edit. An upstream PR's prompt has no such block. A refresh
that merged the base tells the model to read files again, because the session
resumes with what it read before the merge.

There are two command words
(`GitHub::Pull#parse_command`), and both are acted on **only here** — `!reply_only` — so
an upstream PR's "refresh"/"close" is read as prose and answered in text.

**`@opilot refresh`** is the full `dev refresh` treatment
(`Runners::Pr#refresh_one`) with the base merge forced and the CI fix run regardless of
act-state or cap. Built `interactive: false`, so fork pushes go straight through
while a canonical-repo target is refused and the refresh discarded.

**`@opilot close`** closes the PR unmerged (`GitHub::Agent#handle_close`) — the one way to
retire a prototype nobody wants without a maintainer opening GitHub. It needs no
access to the canonical repo: GitHub lets a PR's own author close it, and opilot
opened this one. Closing is not merging, so nothing lands and the "never merge"
rule is untouched. It spends no LLM call, pushes nothing, and writes no state —
the next poll reads the PR as `closed` and sets `pr_done` itself
(`#intents_for_dir`), the same path a human closing it takes, which keeps the flag
in one place so `dev refresh` can still clear it on a reopen. The close runs **before**
the reply, so the reply only states something that already happened; a close that
raises is reported by `#handle_and_ack`'s rescue instead. `close` is matched before
`refresh`, so "close it and refresh" closes — one comment has one outcome, and
refreshing a PR about to close spends a call and a push on a branch nobody reads.
The command is allowlist-gated like every other trigger, and the WP stays shipped:
a closed prototype does not re-open its work package for planning.

`close` is also the **one command word a `pd` spec PR recognises**
(`GitHub::Pull#command_for`), and `GitHub::Agent#handle` checks it *ahead of* the spec branch: a
proposal PR is opilot's own too, so retiring it is the same need — and without the
reorder, "close this" would spend a `revise_proposal` call and push a spec edit.
`refresh` stays off spec PRs, since `Runners::Pr` is keyed by work package and a change
id names no WP dir.

It also **auto-fixes failed CI** (always on). Once checks complete with ≥1 failure,
the detail (annotations, output summaries, failed-job log tails) is cached to
`ci.json`, fixed with `Prompts::PrAuthor.fix_ci`, committed and pushed. The trigger is the
**head SHA**: `gh_pr.json` tracks `ci_acted_sha` (once per commit) and `ci_attempts`
(`OPILOT_CI_MAX_ATTEMPTS`, default 5; past the cap it posts a one-time "needs a
human" note and sets `ci_gave_up`). It acts on the *first* failure rather than
waiting out slow jobs, never acts in the same tick as a comment trigger, ignores
`OPILOT_CI_IGNORE_CHECKS`, and needs no allowlist. A green verdict is cached
(`ci_quiet_sha`) only once the commit has **settled** (`CI_SETTLE_SECONDS`) — checks
register over time, so a just-pushed commit can look green before its failing jobs
appear. Check-run reads are fully paginated (`auto_paginate` is off by default,
which would truncate a big CI matrix).

**Tracked upstream PRs** (`GitHub::UpstreamPull`) — open PRs on a registry `upstream` that
@-mention opilot, except the bot's own (`own_pr?`). Found via the search API so a
an LLM call is spent only on real mentions. The trigger is a prompt addressed to
opilot, not a review pass over other people's work; what differs is write access,
so these intents are `reply_only` — read-only fetch, answered in text
(`Prompts::PrAdvisor.pr_review`), never pushed. Applicable code still lands: for lines already
in the diff the review emits a `SUGGESTIONS:` block
(`Prompts::PrAdvisor::SUGGESTION_CONTRACT`) that `GitHub::Agent#post_suggestions` posts as a review
of inline `suggestion` comments (anchored to the head SHA, `event: COMMENT`) — the author
applies each with one click; a bad line range 422s and falls back to prose. A
failing CI run is read too (keyed by head SHA), so "why is CI red?" gets an
explained answer. State lives in `pr_reviews/<owner>-<repo>/<number>/` (the name
predates this framing; renaming it orphans every tracked PR's act-state).

**Off unless `OPILOT_TRACK_UPSTREAM_PRS` is set, and it also needs
`OPILOT_ALLOWED_GH_USERS`** — the only source reaching outside opilot's own PRs.
The startup banner names which of the three states the run is in, since "scanned
nothing" and "not scanning" look identical in the log.

### matrix-agent (chat interface)

`./opilot agent matrix`, and part of `./opilot agent` when `MATRIX_HOMESERVER_URL`,
`MATRIX_ACCESS_TOKEN` and `MATRIX_ROOM_ID` are set. It answers messages addressed to
opilot in **one** room (`Matrix::Pull` → `Matrix::Agent`). **The command words are
OpenProject's**, each naming its work package first because a room has none of its
own (`Pull#parse`): `health <id>... [focus]` (at most `Pull::MAX_IDS`),
`grill|summarize <id> [focus]`, `build|fix <id> [direction | option number]` and
`create wp <id> <what>`. **Any other text is chat**, as in an OpenProject comment; a
command word with no id first gets a reply that says so. It runs in the same process
as the other loops because every command writes the same work-package state and
reads the same clones. opilot reacts 👀 when it starts, as in OpenProject.

**`build` and `create wp` are OpenProject::Agent's own handlers**
(`OpenProject::Agent#handle_elsewhere`), run on a fresh fetch of the work package.
Every note they would comment — options, the approach note, NEEDS_INFO, the PR
links — goes to the Matrix thread instead (`post_note`'s reply sink), and nothing is
commented on the work package. The offer names the id (`@opilot build #1323 2`), and
the state is shared: an option offered in the room can be picked in OpenProject. The
trigger key is `matrix:<event id>`, which keeps `create wp` idempotent. `create wp`
still needs `OPILOT_ALLOWED_OP_USER_IDS` (`CreateWp.enabled?`). So a Matrix allowlist
user can open a draft PR on the fork and create work packages — the same reach as an
OpenProject allowlist user. Unlike in OpenProject, a crashed handler is answered in
the thread: there, the 👀 stays on the comment; here, the reader would wait. **The
build notes have no audience rule**: the planner reads internal comments and is told
its reply is internal, which holds only because the room is trusted. **A build from
the room leaves no record on the work package** — the PR body's link is defanged, so
the GitHub tab does not show it either. `create wp` off is answered every time in the
room, not once per work package (`#on_work_package`).

`grill` and `summarize` are room chat with the lens instruction
(`Prompts::Advisor.lens`) on the named, freshly fetched work package.

**Chat is `./opilot chat` posted to the room** (`Prompts::Advisor.room_chat`, the
`advisor` role): the model reads every mirror under `/state` and the clones, plus
the MCP tools. A room has no work package, so a work package the message names
(`#1323`, `PROJ-7` — never a bare number) is fetched first (`fetch_single_item`);
without that, chat sees only what an earlier run mirrored. **One session per Matrix
thread** (`matrix/<host>/sessions/<root event>`): a top-level message starts one and
syncs the clones, an `@opilot` message in its thread resumes it (`room_follow_up`),
and every answer goes into that thread. **Internal comments are kept out by the prompt only**
(`ROOM_AUDIENCE`) — Ruby cannot filter a free-form answer as it filters the health
report, and `/state` holds every mirror and the logs — so the room is trusted at the
operator's own level. That was a deliberate choice; keep membership to match.

- **The commands are a fixed table, never passed to `CLI`.** A pass-through would
  hand room members `reset`, `dev build` and `op wp create`.
- **It refuses to start without `OPILOT_ALLOWED_MATRIX_USERS`.** A Matrix user is
  not an OpenProject user, yet reaches whatever `OPENPROJECT_TOKEN` can read.
- **The report is public** (`HealthCheck#run(internal: false)`): room members are
  not an OpenProject audience, so findings citing an internal comment stay out.
  The allowlist decides who may *ask*; every room member *reads* the answer,
  including public text of work packages they may not open in OpenProject — so
  keep room membership to people with that access.
- `setup` refuses a missing config, a bad token and a room the bot has not
  joined (`/joined_rooms`): an unjoined room syncs as empty, like a quiet one.
- A *reply* to opilot's own message mentions opilot through `m.mentions`, so it is
  chat too. A plain message in a thread is not a reply (`is_falling_back`); clients
  should add no mention to it, so it is ignored — start it with `@opilot`, as in
  OpenProject. (Not yet checked against Nheko.)
- **The first sync answers nothing**, so history is never replayed. The sync token
  advances only after a batch is handled; handled event ids, and a `txn_id` derived
  from the trigger, stop a second answer after a crash.
- It addresses opilot by `m.mentions` or a leading MXID / `@localpart` / display
  name (Element's pill puts the display name in `body`). It never answers an
  `m.notice` (bot loops) or its own messages, and ignores invites and other rooms.
- **The room must be unencrypted**: there is no Ruby Olm/Megolm library. An
  encrypted event logs one warning per run. Replies are plain-text `m.notice`
  threaded to the trigger; Markdown is not rendered.
- `Clients::Matrix` is the runner's client, over `Clients::HTTP` with
  `bearer: true`. The model never reaches Matrix, so no gateway is involved.
- **The command words live in one table, `CommandWords`**, read by both
  `OpenProject::Pull#parse_command` and `Matrix::Pull#parse`; each keeps its own
  argument rules. An alias added there reaches both interfaces.

### Terminal modes (`dev`)

- **`dev build <id>...`** (alias `dev fix`) — fetch by id (ignoring filters), run a
  plan/approve loop (`[y]es / [s]kip / [d]rop / [c]hat / [r]e-plan`) per id, ship each
  approved plan as a draft PR. One failure doesn't abort the rest. A fix with more than
  one shape is offered as the same numbered options first
  (`#prompt_option_choice`) — a number picks one, free text is direction of the
  operator's own — so a ticket behaves the same at the console as in the thread. A
  one-shape fix names its approach the same way, but the operator already sees it
  streamed live and still has to say `[y]es` before anything is built — there is
  no auto-ship at the console.
- **`dev commit <id>...`** — stop after the local commit. A later `ship` finds the
  branch (`branch_has_commits?`) and goes straight to publish.
- **`dev plan <id>...`** — stop at the approved plan.
- **`dev health <id>...`** — the `@opilot health` check (`Runners::Health` →
  `OpenProject::HealthCheck`), printed to the terminal; it posts nothing, so a prompt change can
  be tuned on a real work package first.
- **`dev refresh <id|pr-url>...`** — refresh shipped PRs (`Runners::Pr`). A URL is matched
  against local state, else *adopted* via the OpenProject ticket link in the
  description's top 15 lines; a WP id with no state is *discovered* by searching each
  upstream for open bot-authored PRs mentioning the id, adopted only after verifying
  author = bot login and the ticket link (the author check is the trust boundary —
  `pr` pushes to the PR's head branch). Per PR: sync to the head; merge the base
  **only when the branch has had no commits for over a day** (judged on the head
  commit's date, so a fresh comment doesn't block a merge and a just-pushed branch
  doesn't churn merge commits); fix failing CI regardless of act-state or cap (a
  failure past GitHub's ~1-month log retention has no detail left, so it falls back
  to base-merge + push); address comments newer than opilot's last action (no
  mention or allowlist gate — the point is sweeping feedback that never pinged
  opilot). Pushed to the fork after a `[y]es push / [d]iscard` prompt. The summary
  is posted as a 🤖 comment and the cutoff advances so gh-agent doesn't re-handle it.
- **`chat [message]`** — free read-only conversation over the local mirrors, never
  fetching, planning, or shipping. `.opilot/` is mounted read-only at `/state`, so
  `Prompts::Advisor.free_chat` orients the LLM at the layout and it Greps/Reads from there.
  Fresh per-run session; needs no tokens or allowlist. **It reads only what another
  run already mirrored** — a `dev` verb or an agent tick. Nothing seeds the cache on
  its own: `op wp get` prints a work package but caches nothing, so a WP opilot has
  never worked on is not visible to `chat`.

### appsignal (production errors)

`./opilot appsignal` turns an AppSignal exception incident into a work package and
a draft PR (`Runners::AppSignal`). It is an **integration** — the system it reads —
so it sits beside `op` rather than under `dev`, per `cli.rb`'s own rule; unlike
`op` it goes through `CLI#session`, because `fix` calls the LLM and publishes.

**`apps` and `incident list|get` only read** (`Runners::AppSignal::READ_COMMANDS`),
with `op`'s contract: JSON on stdout, notes on stderr. They call no model, so they
skip the guard, `CLI#session`, and — in `./opilot`'s `_needs_harness` — every
container. `incident list` reads `paginatedExceptionIncidents`; its `timeframe`
argument is not offered, because live it was ignored alone and matched nothing
with `exceptionQuery: TIMEFRAME`. `namespaces` is `[String]` there, not `String`.

**The command exists because of its guard, not in spite of it.** `TODO.md` carried
an AppSignal integration for a long time and blocked it on one thing: opilot must
not hand user data to a third-party model. `fix` therefore **refuses to run unless
the model is local** (`#require_local_inference!` → `Context#inference_privacy`),
and it **fails closed**. The refusal names WHY (`Context#inference_privacy`), because
"inference-gw could not be asked" and "it resolves to a public address" look identical
from the outside and send the reader to different files.

**inference-gw answers "is the model local?", not the runner.** The new `GET /upstream`
route reports the address inference-gw **pinned at boot** — the address every inference
request will actually reach. The runner must not resolve `OPILOT_INFERENCE_URL`
itself (`context.rb`: *"The runner never calls it directly"*); a second lookup
could answer differently, and "usually agrees" is not a standard for a
data-privacy gate. The route sits after the gateway-token check and **before**
`mapPath`, whose allowlist is about the *upstream's* paths and would refuse it.
The address is judged against an explicit list of non-public ranges
(`Context::NON_PUBLIC_RANGES`) rather than `IPAddr#private?`, which misses the two
that matter here: **`0.0.0.0/8`**, where Docker Desktop's `host.docker.internal`
resolves (`0.250.250.254`) — refusing it would refuse Ollama on the developer's
own Mac — and `100.64.0.0/10`, which is what Tailscale hands out.

**Reading one incident takes FOUR calls across two of AppSignal's APIs**
(`Clients::AppSignal`), and that shape was established by probing a live account,
not from the documentation, which is wrong or silent on most of it:

1. GraphQL `incident(incidentNumber:)` → the **digest**, and the metadata
2. V2 `POST /api/v2/tracing/traces/errors` → a `trace_id` for that digest
3. V2 `POST /api/v2/tracing/trace/error` → the **request payload**, plus headers,
   tags and a `stacktrace_id`
4. GraphQL `backtrace(id:, revision:)` → the full frame list

Two of those are load-bearing and non-obvious. **The payload is only in V2
tracing**: GraphQL's documented `sample { params }` returns null for every
incident tried, even with `hasSamplesInRetention: true` and every documented
argument, and AppSignal's MCP server does not expose params at all. The payload is
what turns "Invalid params" into a diagnosis — for the incident this was built
against it was `{"id":1,"jsonrpc":"2.0","method":"initialize"}`, an initialize
call with no `params` key, which *is* the bug. **The backtrace is behind a
separate query**: `ExceptionIncident` carries only `firstBacktraceLine`, and the
frames hang off a `stacktrace_id` that only the V2 span reports — so step 4
depends on step 3, and the order is not incidental.

**One credential does all of it** (a personal API token). An earlier version used
a scoped MCP token, which is a strictly better credential — until the payload is
needed, at which point a personal token is required anyway and holding a narrow
one beside it buys nothing. GraphQL takes its token only as a URL query
parameter, so `#scrub` removes it from every raised message; V2 takes a Bearer
header and never puts it in a URL.

This is the **runner's** client, and there is deliberately no gateway sidecar:
mcp-gw and inference-gw contain the *harness*, which reads untrusted text. The runner
already holds the GitHub and OpenProject tokens. The model never reaches
AppSignal — it reads the cached `incident.json`.

**`fix` mostly delegates.** Once the work package exists, `Runners::Fix#ship_ids` is
already the whole plan → approve → implement → publish pipeline with its own
prompts; nothing about a fix that started at an incident makes it different. What
is new is only: read the incident, draft one work package, create it. Every
irreversible step is preflighted **before** the LLM call — the guard, the harness,
the publishing token, and `:add_work_packages` — because a work package can never
be deleted. For the same reason the draft is shown for a `[y]es/[a]bort` answer,
the payload goes through the create form first, and `wp_id.txt` makes a re-run
report the existing work package rather than mint a second one for one error.

### pd (product development)

`./opilot pd <subcommand>` is a spec-driven pipeline, separate from the bug-fix
modes: OpenProject Documents → an [OpenSpec](https://github.com/Fission-AI/OpenSpec)
change proposal reviewed as a PR → generated work packages → one implementation run
per WP → archive. It has its own namespace because the bug-fix verbs also take a
work-package id while meaning something else entirely. Like every mode it publishes
as the contributor bot. Implemented: M0–M3.

The stages (`init`, `intake`, `propose`, `generate-wp`, `implement`), the
three-copy spec store, attachment conversion, and the `openspec` CLI wrapper are
documented in **[`lib/opilot/pd/CLAUDE.md`](lib/opilot/pd/CLAUDE.md)** — read that
before touching anything under `lib/opilot/pd/`.

## Commands

```bash
# Any command takes a leading `--profile <name>` (or OPILOT_PROFILE): .env.<name> is read
# after .env, last definition wins. One .opilot/ serves every profile.
# Run every agent loop (polls every 20s; Matrix only when configured) — the normal way to run opilot.
# `agent op` / `agent gh` run one.
./opilot agent
./opilot agent matrix   # only the Matrix room: chat, and the @opilot words with the WP id first

# Plan and ship work packages by id (terminal approval; `dev fix` is an alias)
./opilot dev build <id>...
./opilot dev commit <id>...   # stop after the local commit — no push, no PR
./opilot dev plan <id>...    # stop at the approved plan
./opilot dev health <id>...  # check the WP for drift; prints, posts nothing

# Refresh shipped PRs: merge base, fix CI, address new comments, push (confirmed)
./opilot dev refresh <id|pr-url>...

# Free read-only chat about the local mirrors
./opilot chat [message]

# Read the OpenProject API directly — one command per client method, JSON on
# stdout. `./opilot op --help` lists them all.
./opilot op wp get <id>
./opilot op wp list --filter 'subject~login'
./opilot op wp create --project <id> --type <name> --subject <text> [--dry-run]   # the one write
./opilot op wp form --project <id> --type <name> --required   # what it demands; creates nothing
./opilot op cf items <id>            # a hierarchy custom field's allowed values

# Read GitHub as the contributor bot — JSON on stdout, reads only.
./opilot gh pr list                  # the bot's open PRs (what gh-agent polls), each with
                                     #   the state dir that tracks it ("tracked": null if none)

# Production errors → a work package and a draft PR. REFUSES a public inference
# endpoint. A bare number is `fix`.
./opilot appsignal fix <incident-number> [--project <id>] [--type <name>] [--app <id-or-name>]
# Read-only, JSON out, no model and no containers.
./opilot appsignal apps
./opilot appsignal incident list [--state open|closed|wip|all] [--sort last|total|id] [--search <text>] [--limit <n>] [--page <n>]
./opilot appsignal incident get <incident-number>

# Product development (spec-driven)
./opilot pd init <project-id> [--repo <name>]
./opilot pd intake <project-id> <change-id> [--doc-id <id>]...
./opilot pd propose <change-id>
./opilot pd generate-wp <change-id>
./opilot pd implement <wp-id>...

./opilot status   # planned/shipped work packages, then each OpenProject project: role, may comment, may create WPs
./opilot usage     # OpenRouter spend: account balance, this key, model pricing
./opilot reset     # delete .opilot/ (clones included)

# Tests
docker compose run --no-deps --rm runner bundle exec rake
docker compose run --no-deps --rm runner bundle exec ruby -Itest test/opilot/openproject/agent_test.rb

# Rebuild runner image (required after editing Gemfile)
docker compose run --no-deps --rm runner bundle lock
docker compose build runner
```

## Architecture

Four Docker containers orchestrated by `compose.yml` (three plus `mcp-gw`, which
starts only when `OPILOT_OP_MCP` is set):

- **Runner** (Ruby 4.0) — the agent. Polls OpenProject, dispatches intents, calls
  the LLM, pushes branches, opens PRs. Does all real git.
- **Harness** (Node 26 + [pi], compose service `harness`, `Dockerfile.harness`) —
  wraps `pi --mode json` via `harness/server.js` on port 47291 (internal network only,
  never published), which translates pi's JSON event stream into the frame
  shapes `lib/opilot/harness.rb` (`OPilot::Harness`) parses. Any model is one
  `OPILOT_MODEL_HEAVY` away. Working directory is
  `/repos` with every worktree at
  `/repos/<name>`; `--no-context-files` stops pi auto-loading a repo's
  CLAUDE.md/AGENTS.md, so the plan/implement prompts tell it to read each
  target repo's directly instead. Its Bash grant is **read-only git** —
  history for context, but no commit, push, or non-git command. The one
  exception is **`git rm` and `git clean`**, unlocked only when the grant
  carries `write`/`edit`. pi ships no delete tool, so without them the model
  could not remove a file at all (opf/openproject#24916). git rather than `rm`
  because git contains the blast radius itself: a pathspec outside the work
  tree is refused, nothing under `.git/` is tracked, and `rm` reaches only
  tracked files, which `git checkout` restores; `clean` is capped at `-x`/`-X`
  (the *ignored* `pd` spec tree) and `-ff`. Keying it to the write grant is
  what keeps `TOOLS_READ` genuinely read-only — plan and chat read
  prompt-injectable work-package text, and that contract is enforced in the
  guard, not in the prompt stating it. Two
  extensions load via `--no-extensions -e` (repeatable): `pi-guards.ts` (pi's
  only PreToolUse-style hook) enforces that plus the write confinement: no
  writes outside `/repos`, and **none into any `.git/` directory** — that one
  is not cosmetic, since `.git/config`'s `diff.external` and
  `core.fsmonitor` run programs on allowlisted read-only subcommands, and
  `.git/hooks/pre-commit` would execute in the *runner*, which holds the
  GitHub token. Writes are checked on the resolved path by exact segment
  match, so `.gitignore`/`.github/` stay editable. MCP tools pass the guard only
  when the run's `--tools` names them. `pi-mcp.ts` registers the granted MCP
  servers, whose configs `server.js` passes it, with **pi's built-in MCP
  client** (`-e builtin:mcp`); `server.js` loads both only for a grant that
  holds `op_query`/`gh_query`, so every other run opens no MCP connection (see
  the MCP gateway entry below).

  pi always talks to inference-gw at `http://inference-gw:47292/v1`, resolving its
  `apiKey` to `OPILOT_GW_TOKEN` (a fixed handshake value, not a secret) — the
  real key never reaches this container. `server.js` decides which provider
  config pi gets from **the provider prefix on `OPILOT_MODEL_HEAVY`**:
  `openrouter/…` starts from `pi-models.json` in git, anything else generates one
  (`buildModelsJson`). That prefix is the only signal, deliberately — a second
  "mode" variable could disagree with the slug.

  **OpenRouter's Claude models use `anthropic-messages`, re-declared with their
  own `baseUrl`** (`buildOpenRouterModels`). The Anthropic SDK appends
  `/v1/messages` to it, so these models take the bare inference-gw address
  while every other API takes `…/v1` (`baseUrlFor`); the provider's `/v1`
  would make the path `/v1/v1/messages`. The entry copies the catalog's
  metadata, because a `models` entry inherits none of it (without `input`, pi
  silently drops pictures). The SDK presents the gateway token as `x-api-key`,
  which inference-gw accepts beside the Bearer token and always deletes.
- **Inference gateway** (Node 26, `gateways/inference-gw.js`) — the harness's **only** route to a model,
  and **containment is its load-bearing job, not authentication**. It was once
  called `authgw`, after the only optional thing it does. It does four things,
  and holding the key is that optional one: a **fixed upstream**
  (`OPILOT_INFERENCE_URL`, default `https://openrouter.ai/api/v1`), an
  **address pinned at boot** and re-used per request (closing DNS rebinding;
  re-resolved only after a connection fails), a **path allowlist**
  (`chat/completions`, `messages`, `responses`, `models…`, `credits`, `key` —
  everything else 403s, notably Ollama's `/api/pull`, which takes an arbitrary
  registry host), and the key swap.

  It validates the fixed gateway token, then **deletes** the incoming
  `Authorization` before setting whatever `OPILOT_INFERENCE_AUTH` names
  (default `Authorization: Bearer {key}`, `api-key: {key}` for Azure OpenAI).
  The delete is unconditional and load-bearing: a set-without-delete on a
  differently-named header would ship the gateway token to a third party.

  Every client speaks a uniform `/v1`; inference-gw re-applies the upstream's own
  path prefix, so `/v1/chat/completions` reaches `/api/v1/chat/completions` on
  OpenRouter (and `/v1/messages` reaches `/api/v1/messages`). That is why `./opilot usage` (`Clients::OpenRouter`) asks for
  `/v1/credits` and `/v1/key`. It converts **headers, never protocols** — the
  wire format is pi's `api` field (`OPILOT_MODEL_API`), not inference-gw's concern.
  A keyless self-hosted endpoint still goes through it; "no secret to hide" is
  not a reason to bypass containment.
- **MCP gateway** (Node 26, `gateways/mcp-gw.js`) — the harness's only route to the OpenProject
  MCP server, on whenever the harness is (`OPILOT_OP_MCP`
  defaults **on**; set it to `0`/`false`/`no`/`off` to disable). Same
  containment shape as inference-gw — a fixed upstream (`OPENPROJECT_URL`), an
  address pinned at boot, and a swap of the handshake token for
  `OPENPROJECT_TOKEN` (basic auth, `apikey:<token>`) — but the allowlist is on
  the **JSON-RPC request body**, not the path: every call is the same `POST
  /mcp`, so mcp-gw parses it and allows only the handshake (`initialize`,
  `notifications/initialized`, `notifications/cancelled`, `ping`),
  `tools/list`, and for `tools/call` only eight read-only operation names —
  listed once in the server registry `gateways/mcp-ops.json` (path, grant token,
  description and operations per server), which mcp-gw, `server.js` and
  `Clients::OpMcp` all read. The instance's own
  `tools/list` answer is also trimmed to those eight before it reaches pi, so
  the model is never shown a tool it cannot call. A second route, `GET
  /tools`, answers the runner with the **unfiltered** list — logged once per
  **process** (`Helpers#report_mcp_status`, guarded by
  `Helpers.first_mcp_report?` since `./opilot agent` sets up as many as three loops;
  the same check decides `Helpers#op_mcp_live?`) as
  one short line: how many tools the allowlist passes, and how many write tools
  the instance has enabled. Counts, not names — opilot cannot disable those
  anyway, only an administrator can. `OPENPROJECT_TOKEN` can write — six of the instance's MCP
  tools do — so this allowlist is the actual control, not a refinement one.

  **pi's own MCP client calls mcp-gw**, so mcp-gw speaks enough streamable HTTP
  for it: the session headers, 405 for `GET`/`DELETE`, and an `initialize`
  narrowed to `tools`, so the client never asks for a method mcp-gw refuses.
  mcp-gw stays containment only. pi coerces arguments from each schema and cuts
  text over 20 KB; what it cannot know is which fields of an answer matter, so
  `pi-mcp.ts` trims each answer in a `tool_result` handler (`harness/mcp-shape.js`):
  a work-package search to the fields a plan reads (full records run ~8 KB each),
  a GitHub record to its useful keys.

  **The grant names every MCP tool.** `op_query`/`gh_query` are grant *tokens*;
  `server.js` (`expandGrant`) turns each into its server's exact
  `mcp__<server>__<op>` names for `--tools`, which filters MCP tools like
  built-in ones — an unnamed tool is never registered, which also keeps
  `codemode`, `tool_search` and pi's resource tools out. Tools are `direct`
  exposure, about 2,000 tokens of schema per call for OpenProject. A 404 ("MCP
  server is not available") is a normal per-instance state: the tools are absent,
  and the prompt line says that is fine — the MCP server is an Enterprise add-on
  an administrator must enable.
**There is no egress proxy.** A tinyproxy sidecar used to sit beside inference-gw,
allowlisting a couple of documentation hosts for Claude Code's WebFetch. pi
ships no fetch tool — its built-ins are `bash, edit, find, grep, ls, read,
write`, and Bash is confined to read-only git — so nothing could use it, and
its logs showed zero requests across every recorded run. It was also the only
service straddling `internal` and `egress`, which made it a bridge *out* of the
contained network rather than a restriction on one. Removing it made the
harness's egress strictly zero-except-inference-gw (plus mcp-gw, per above), and means
any future outbound path has to be added deliberately instead of already
being there.

[pi]: https://github.com/badlogic/pi-mono

`./opilot` handles first-run setup (`.env` wizard, cloning each repo) then invokes
the runner. `compose.yml` mounts key on `SCRIPT_DIR`, exported as an absolute host
path so clones mount at their real paths (the agent computes host paths that must
resolve identically inside the container); it defaults to the current project, so
bare `docker compose run …` works from the repo root.

### Core Ruby modules (`lib/opilot/`)

**Zeitwerk autoloads `lib/opilot/`** (`lib/opilot.rb`), so `require "opilot"` is
the only project require a caller needs. The rule is **one constant per file,
named after the file**, and **a folder is a namespace**: `openproject/` holds the
op-agent (`OpenProject::Agent`, `::Pull`, `::Intent`, `::ItemPictures`,
`::HealthCheck`), `github/` the gh-agent (`GitHub::Agent`, `::Pull`,
`::UpstreamPull`, `::PrCache`, `::Intent`, `::Publish`), and `runners/` the
terminal commands (`Runners::Fix`, `::Pr`, `::Health`, `::Op`, `::AppSignal`, …).
These are not the API clients, which stay `Clients::OpenProject` and
`Clients::GitHub`. Acronyms are listed in the loader's inflections. Four places are not autoloaded, because they reopen a module or hold
several constants: `helpers/` (required by `helpers.rb`), `prompts/_shared.rb`
(by `prompts.rb`), `roles.rb` (by `harness.rb`) and `clients/openproject/errors.rb`
(by `openproject.rb`). A file still requires the **libraries** it uses (`git`,
`json`, …): nothing loads them at boot any more. `test/opilot/loader_test.rb`
eager-loads everything, so a file whose name does not match its constant fails
in CI.

| File | Role |
|------|------|
| `cli.rb` | Arg parsing and dispatch — the one place args are validated, config loaded, the log header stamped. `--help` works in any position (except `chat`'s free-text tail) |
| `ui.rb` | Help text — the single home for every command description; `PD::Runner#usage!` renders `#pd_usage_text` rather than duplicating it |
| `context.rb` | Singleton config — env vars, paths, allowed users, the repo registry |
| `helpers.rb`, `helpers/` | Shared helpers, one file per concern, all reopening `Helpers`: `state` (paths under `.opilot/`, `ItemState`), `contracts` (the OPTIONS / WORK PACKAGE / HEALTH / ARTIFACT parsers), `work_packages` (mentions, links, the create payload), `terminal` (logging, prompts), `git` (branches, syncing, commits, the push-safety rule), `pipeline` (`#llm` and plan → implement → PR) |
| `repo.rb`, `registry.rb` | `Repo`, and `Registry` — loads `repos.json`, resolves clone paths, `by_upstream` |
| `harness.rb` | HTTP client to the harness container; per-WP session IDs |
| `roles.rb` | Loads `prompts/*.yml`, the roles the model plays (grant, model, memory) — every LLM call names one via `Helpers#llm` |
| `prompts.rb`, `prompts/` | All LLM prompts. Each role is a pair in `prompts/`: `<role>.yml` (grant, model, memory and charter) and `<role>.rb`, the module holding that role's builders and whatever only that role uses (`Prompts::Planner.plan`, `Planner::OPTIONS_CONTRACT`, `Auditor::HEALTH_CONTRACT`, `Advisor::LENSES`). What several roles share is in `prompts/_shared.rb`: the text blocks (from `prompts/_blocks/`), `Prompt`, `Prompts.charter`, and the `Sections` helpers; `prompts.rb` only loads them. A builder returns a `Prompts::Prompt` tagged with its role, and `Helpers#llm` refuses one sent under another role. Everything opilot publishes (WP comments, PR replies and descriptions, plans, spec proposals) is written in ASD-STE100 Simplified Technical English — stated once in `Prompts::PLAIN_ENGLISH` and sent in the system prompt of every role that publishes prose (each role module's `SYSTEM_RULES`, read by `Prompts.charter`), never re-worded per prompt. `Scribe` alone keeps it inline, because its commit subject is out of scope. Code and commit messages are out of scope |
| `openproject/agent.rb` | Main event loop — dispatches the three intents, `:chat`, `:ship` and `:create_wp` |
| `openproject/create_wp.rb` | `@opilot create wp` — the allowlist gate, the one LLM draft, the form preflight, the creates, the links and the reply; see "`:create_wp`" below |
| `openproject/pull.rb`, `openproject/intent.rb` | Polls OpenProject; parses `@opilot` comments into `OpenProject::Intent`s |
| `openproject/item_pictures.rb` | Mirrors a work package's pictures beside its `item.json`, rewrites the inline references to the local files, and indexes them in `pictures[]` |
| `openproject/health_check.rb` | `@opilot health` and `dev health`: the fact rules, the one LLM call, the composed report |
| `github/agent.rb` | `gh-agent` loop — own PRs: reply + code + push; upstream: read-only. `#sources` keeps the banner honest |
| `github/pull.rb`, `github/intent.rb` | Polls opilot's own open PRs (one seen merged/closed is stamped `pr_done` and dropped for good; `pr` clears it on reopen); yields `GitHub::Intent`s and per-head-SHA `:ci` intents |
| `github/upstream_pull.rb` | Tracks registry upstreams for PRs mentioning opilot; `reply_only` intents. `#enabled?` gates on the flag **and** an allowlist |
| `github/pr_cache.rb` | PR-content cache (`pr.json`, keyed by `updated_at`), mention matching, fresh-comment filtering, CI cache (`ci.json`, keyed by head SHA) |
| `github/publish.rb` | Pushes branches to the fork; opens cross-repo draft PRs via Octokit |
| `matrix/agent.rb`, `matrix/pull.rb`, `matrix/intent.rb` | The Matrix chat interface: syncs one room, turns the `@opilot` command words (work package first) and chat into `Matrix::Intent`s, answers with an `m.notice` in the trigger's thread; `build`/`create wp` via `OpenProject::Agent#handle_elsewhere` |
| `runners/fix.rb` | Terminal `dev build`/`commit`/`plan` — one pipeline named by where it stops |
| `runners/pr.rb` | Terminal `dev refresh`, and gh-agent's `@opilot refresh` via `#refresh_one` |
| `runners/health.rb` | Terminal `dev health` — prints `OpenProject::HealthCheck`'s report, posts nothing |
| `runners/op.rb` | Terminal `op` — one command per `Clients::OpenProject::Client` method it exposes. Three rules hold: **stdout is data** (JSON only, diagnostics to stderr, never `log_script`), every action **reads except `wp create`**, and **`--type` is required of every payload**. `wp form --required` is how you learn what else a project demands. The file header argues all three — read it there rather than re-deriving them |
| `runners/gh.rb` | Terminal `gh` — GitHub read as the contributor bot, with `runners/op.rb`'s contract (JSON on stdout, reads only). `pr list` joins `Clients::GitHub#open_prs` with the local PR dirs, so an open PR nothing tracks shows `"tracked": null` |
| `runners/appsignal.rb` | Terminal `appsignal` — incident → work package, then hands off to `Runners::Fix#ship_ids`. Owns the local-model guard, and every preflight runs before the create. Also the read commands `apps` and `incident list\|get` |
| `runners/status.rb`, `runners/reset.rb` | Terminal `status` (`.opilot/`, then read-only OpenProject calls: each visible project with the token's role and whether it may comment and create work packages; a failed read is reported, never fatal) and `reset` (deletes `.opilot/`, after a confirmation) |
| `clients/appsignal.rb` | AppSignal's GraphQL + V2 tracing APIs, assembled into one incident: metadata, the request payload, and the backtrace. The runner's client, never a tool for the model |
| `clients/matrix.rb` | Matrix Client-Server API: whoami, display name, `/sync`, `m.notice` replies, reactions, typing. Over `Clients::HTTP` with a Bearer header |
| `command_words.rb` | The `@opilot` command words (`build`/`fix`, `create wp`, `health`, the lenses), shared by the OpenProject and Matrix parsers |
| `clients/inference_gw.rb` | inference-gw's `GET /upstream` — the pinned inference address, which is what `Context#inference_privacy` judges |
| `clients/openproject.rb` | The OpenProject SDK namespace, `Clients::OpenProject`; it only requires the parts below |
| `clients/openproject/base.rb`, `client.rb` | `Client < Base` is the REST client. `Base` holds the transport (`#url`, `#get`/`#post`/`#patch`, `#collection` for a filtered, paginated list); `Client` mixes in one endpoint module per area — `work_packages` (the reads and every write), `projects`, `instance`, `attachments`, `documents`, `notifications` (the token user's own inbox, and marking it read). `#add_comment` is the funnel every WP comment passes through, so it demotes markdown headings to bold — the activity tab is a narrow column. Every endpoint returns a `Response` (`errors.rb`, `response.rb`). Callers read `#code` and `#body`; `#value!` returns the body or raises a typed `Clients::OpenProject::Error` — `NotFound`, `Forbidden`, `Conflict`, `ValidationFailed`, `RateLimited`, `ServerError`, `InvalidResponse`, or `NetworkError` for no answer at all. The error keeps `code` and `body`, and the body never goes into the message. An update whose `lockVersion` read fails returns that read, not a 409. Every request sends `User-Agent: opilot (+https://github.com/opf/opilot)` (`HTTP::USER_AGENT`) |
| `clients/openproject/{query,href,payload,resource,lookup}.rb` | Logic over the endpoints. `Query` builds `filters`/`sortBy` values; `Href` the path of every payload link; `Payload` the shared request bodies (the work-package create body); `Resource` reads a v3 body (type list, `display_id`, `create_wp_allowed?`, link titles and ids, a schema's fields and a form's required ones, custom-field values). `Lookup` resolves names and ids: status, type, priority, version, principal, a field's payload key, a semantic work-package id or project identifier to its numeric id, a schema by href, a form field's allowed values (inline, or read through a hierarchy field's items link — only a FORM schema renders them), and pagination (`#all_pages`, every page of any collection; `#all_work_packages` on top of it). A `Lookup` resolver returns `nil` for "read, not there" and raises the typed `Error` for "could not read" (`AmbiguousName`, with no code, for a name that matches twice) — callers word those differently. It caches, so build one per run |
| `clients/github.rb` | GitHub API (Octokit) |
| `clients/http.rb` | Shared HTTP transport with Retriable exponential backoff |

### The `pd` pipeline (`lib/opilot/pd/`, namespace `OPilot::PD`)

Its own namespace and its own doc — see
**[`lib/opilot/pd/CLAUDE.md`](lib/opilot/pd/CLAUDE.md)** for the file table and
every stage. It shares nothing with the bug-fix flow but the core above, and
autoloading keeps that boundary: nothing under `pd/` loads until code names a
`PD` constant, and `PD::Intake` is lazier still, keeping roo/nokogiri/rubyzip out
of runs that never read a document. The one exception is `PD::ChangeStore`, which
`GitHub::Pull` names on every tick because identifying a spec PR needs the store's
layout.

### Per-work-package state machine

1. **Poll** — `OpenProject::Pull#poll_intents` fetches WPs matching the comment-search filter and
   their comments, de-dupes by `last_acted_comment_at`, and drops every comment
   opilot wrote itself (`OpenProject::Pull#own_comment?`, on the author's user id). That guard
   has to be complete rather than best-effort, because the cutoff cannot back it
   up: a reply is always posted *after* the trigger it answers, so it always sits
   above `last_acted_comment_at`, and opilot's own comments quote the command word
   routinely (`#post_options` tells the reader to answer `@opilot build 1`). It
   replaced a record of the last comment id, which covered one reply and no more —
   a handler that posts two left the first one live, and the notes `OpenProject::Pull` itself
   posts were never recorded at all. This is why `OpenProject::Pull#ensure_bot_identity!`
   demands the bot's **user id** as well as its display name.

   A refreshed `item.json` also **mirrors the pictures the work package shows**
   (`OPilot::OpenProject::ItemPictures`), because a screenshot is often the whole report. pi's
   `read` tool inlines png/jpeg/gif/webp/bmp as images, but it has no fetch tool
   and the harness has no egress, so `/api/v3/attachments/<id>/content` in the
   mirrored text is dead until the bytes are on disk **and** the reference points
   at them — which is why the download and `#rewrite_refs` are one operation.
   Nothing here parses an image: the bytes pass through untouched and the decode
   happens in the contained harness, not in the runner that holds both tokens.

   Two reads, not one: the work package's own collection
   (`#work_package_attachments`), plus a per-id read (`#attachment`) for anything
   only a reference names — a picture pasted into a **comment** is claimed by that
   comment (`CommentAttachmentsClaims`), so the work package's collection never
   carries it. Only the by-id route answers for both containers, and it is skipped
   for an id the collection already resolved. Capped at 10MB a picture, 40MB and
   20 attachments a work package; anything else (an SVG is markup to pi, a PDF is
   bytes it will not send) is recorded in `pictures_skipped` with the reason rather
   than downloaded — a reader who attached a screenshot has to learn it was not
   read. Bytes already on disk at the size the API reports are not fetched again,
   so a new comment does not re-download every screenshot.

   **`item.json` carries an `item_version`, and the `updated_at` cache checks it.**
   Without it a work package opilot has already seen keeps the old mirror shape
   until somebody edits it, which for a quiet work package is never — so a new
   field would reach exactly the work packages that did not need it.

   **An attachment read that failed is not the answer "no pictures", and the
   cache gate (`OpenProject::Pull#item_current?`) knows the difference.** A failure sets
   `pictures_pending`, which suppresses the cache for that work package until a
   run finishes, prunes nothing (a bad minute at the API must not delete a
   picture), and carries the last complete index forward (`OpenProject::Pull::PICTURE_KEYS`,
   deliberately *not* in `CARRIED_KEYS`, whose promise is "never dropped").
   Retrying is keyed on the **status code**, not on "it failed": a 429 or 5xx has
   already exhausted the transport's own retries, so it means a bad minute, while
   a 404 means the attachment is gone — a stale reference in a description is
   real, and asking again every 20 seconds forever would only cost requests. A
   403 on the collection is likewise an answer, so the by-id reads still run.
2. **Plan** — the LLM (read-only tools) produces `plan.md`; `NEEDS_INFO` aborts with a
   comment, and on a `ship` trigger `OPTIONS` stops here instead (`options.json` plus
   one comment) until a reply names a number. Every clone is first synced to current upstream
   (`sync_bases_for_reading` → `#sync_base!`) because `./opilot` fetches each base
   once at launch and no run checks the tree back off its fix branch — without this a
   long-lived loop plans against the original clone commit or another WP's leftover
   branch, with nothing in the tree saying so. The whole registry is synced at plan
   time (which repos the fix lands in is the plan's own output); `:chat` syncs just
   the target repos. A **dirty** tree is left strictly alone, and a fetch failure
   warns rather than fails. **Tags and `release/*` are fetched here too**
   (`#fetch_read_refs`, `RELEASE_REFSPEC`) and nowhere else: `#fetch_base` pulls the
   base alone, so without this every tag and release branch sits at clone time while
   the clone still HAS a `release/17.6` to compare against — "is this commit in 17.6?"
   then gets a confident answer off a months-old snapshot. Best-effort, unlike the
   base: a repo with no `release/*` namespace is normal.
3. **Implement** — the LLM (Read/Write/Edit + read-only Bash) works across each chosen
   clone on `bug/<id>-<slug>` in one resumed session; the runner commits
   `[<label>] <title>` per changed repo (`Helpers.wp_label`: `#59942` for numeric
   ids, bare `STC-162` for semantic ones). The title comes from one stateless
   `Prompts::Scribe.pr_title` call on that repo's diff, which keeps the work package
   subject when it names the change and writes one when it does not (a meta ticket
   such as "OPilot showcase: try the commands here"). It is saved to
   `repos/<name>/pr_title.txt`, and publish uses it for the PR title too; a failed
   call or an empty answer falls back to the subject.

   **Cutting a NEW branch clears the clone first** (`Helpers#clear_leftovers!`,
   from `#checkout_branch`, so `pd` gets it too): `reset --hard HEAD` then
   `git clean -fd`. Nothing else removes an untracked file — not a checkout, not
   `#sync_base!` — so one an earlier run left behind rides into the next WP's
   `git add --all` (opf/openproject#24916). **Only** the new-branch path: an
   existing branch may be a run resuming after it died between the LLM writing
   files and the commit. Reset to `HEAD`, never to `origin/<base>`, which would
   rewind a previous WP's branch if it is still checked out. No `-x` — the `pd`
   spec tree is git-excluded by design. Every discarded path is logged.
4. **Publish** — opilot has **one GitHub identity**, the contributor
   (`GITHUB_CONTRIBUTOR_TOKEN`, a bot with no access to the canonical repos); every
   mode publishes as it and commits are authored by it. The branch goes to the bot's
   fork, a draft PR is opened against the repo's upstream and `base` with a
   cross-repo head and `maintainer_can_modify: true`, and the PR link(s) are posted
   back to the WP.

   The body's WP link is **defanged** (`http`→`hxxp`) so OpenProject's GitHub
   integration doesn't clutter the activity tab with a fork PR nobody has adopted;
   `Runners::Pr#op_ticket_id` accepts `hxxp` so opilot reads it back, and
   `opilot-adopt` re-fangs it. The body opens with a bot-only preamble — the
   AI-prototype disclaimer plus an **adopt note** (`opilot-adopt <number>`) telling
   maintainers how to re-publish under their own account, since fork PRs can't run
   secret-gated CI (`#add_adopt_note`; the number only exists post-create, hence
   the follow-up body edit). Both are fenced between
   `GitHub::Publish::BANNER_OPEN`/`BANNER_CLOSE` (`<!-- opilot:banner -->` …
   `<!-- /opilot:banner -->`), because neither is true of an adopted PR:
   `opilot-adopt` deletes exactly that range and prepends `Adopted from #<bot-pr>`.
   **The fence is a published interface** — changing a marker orphans every PR
   opened before the change. The plan gist link sits *outside* the fence, where
   a description edit keeps it, and `opilot-adopt` deletes its line separately.
   The Ticket link is written by the scribe and then checked in Ruby
   (`Helpers.ensure_ticket_link`), since `op_ticket_id` and adoption need the URL.

   Adoption itself is **`tools/opilot-adopt`, one standalone script**. It is the
   only file here aimed at someone who does not run opilot — a maintainer needs
   the script, `git` and an authenticated `gh`, and no checkout — which is why it
   sits in `tools/` rather than `bin/` (what the runner container executes) or
   beside `./opilot` (the operator's launcher). **Its path and name are
   published**: the README's install line and every PR banner's adopt note point
   at them, so moving the file breaks both. It used to be a `gh` alias whose body
   was copy-pasted out of the README, and that body drifted in maintainers' shells
   until an adopted PR kept the whole banner (opf/openproject#24940). A script
   cannot fix drift by itself — a downloaded copy still goes stale — but the
   README's no-install `curl … | bash -s <n>` form always runs the current one.

   It **stays quiet and stops for approval before the first irreversible
   one**. Everything up to the push is local and recoverable (fetch, `checkout -B`,
   the re-authoring rebase), so the prompt sits directly before the push and covers
   the whole publish in one answer. What it shows there is the **three concrete
   commands**, not a prose summary — and each is held in an array that `show`
   prints and the script then executes, so the approved text cannot drift from the
   action. That is also why the description goes to `gh pr create` on stdin
   (`--body-file -`): an inline `--body` is 25 unreadable lines, and the author
   can edit the description on the new PR. Before the prompt it also lists the commits to
   push, refuses a tree with uncommitted **tracked** changes (untracked files
   survive a checkout, so they are no reason to stop), and names the old SHA of a
   local branch it is about to reset. Declining prints the way back to the branch
   you started on, since the checkout has already moved you. The prompt reads
   `/dev/tty`, not stdin — the no-install form has the script itself on stdin — and
   with no terminal it refuses rather than pushing; `--yes` is the way through
   unattended.

   The one push-safety rule is **target-based**: any push targeting a registry
   upstream (`#canonical_repo?`) is **refused outright** (`#refuse_canonical_push?`,
   shared by `open_pr`/`open_spec_pr`, gh-agent's `push_followup`, and the `pr`
   refresh) — the fork is the only place opilot writes, so a canonical target is
   always a mistake rather than a mode. The commit stays in the clone and, for a `pr`
   refresh, the branch is reset. There is deliberately no confirmation prompt to
   answer "yes" to. `protected_branch?` (`dev`/`main`/`master`/`release*`) is the
   backstop under it.

**Preflight, shared across commands.** `ship` refuses without its publishing token
up front rather than after a full plan and implement run (`build`/`plan` need none).
`Helpers#require_clone!` is called from **`Helpers#worktree`**, the funnel every git
operation goes through, because a per-command check gets forgotten — `./opilot`
only *warns* when a clone fails, and `Git.open`'s error names neither the repo nor
the fix. `#ensure_harness!` fails with "start the container" at every entry point that
will call the LLM, not mid-run with a connection error.

`:ship` (`@opilot build`, alias `fix`) is the fix intent: it plans and
implements in one pass, unless the plan call answers with `OPTIONS` and waits for
`@opilot build <n>`. The separate `:plan`/`:approve` intents are **gone** — the
options step replaced plan-and-wait, and the code is reviewed as a prototype on the
PR. The intent keeps the name `:ship` because publishing the prototype is what it
does; only the word people type is `build`, and `./opilot dev build` takes the same
word for the same operation, so one thing has one name wherever it is typed. The
difference is who is watching: the terminal verbs have an operator at the console.
Chat lenses (`grill`, `summarize`) are preset instructions over
the ordinary `:chat` intent (`Prompts::Advisor::LENSES`), with trailing text as a focus hint.

**Health check (`@opilot health [focus]`, intent `:health`)** reports where a work
package is inconsistent with itself. It is **not a lens**: it needs a fact pass, its
own prompt, a parser and a Ruby-composed reply (`OpenProject::HealthCheck`). Two layers:

- **Facts** (`OpenProject::HealthCheck#facts_for`, no LLM) — only rules on exact,
  language-independent data, because the prompt tells the model not to dispute them:
  status meaning from `GET /statuses` (`isClosed`, `isDefault`, looked up by name —
  names are unique), relation labels, timestamps, linked-PR flags
  (`/work_packages/:id/github_pull_requests`, which needs `show_github_content`),
  and commits naming the WP on each registry base (`git log --grep` as a prefilter,
  then a word-boundary match, so `#5994` never matches `#59942`). PR and commit rules
  fire only on the **default** status: "Developed" is open and has merged PRs.
  Anything heuristic — a reopen report, which status-name matching would confuse
  with a subject edit — goes to the model as `history[]` instead.
- **Descendants** (`OpenProject::HealthCheck#descendants`) — the whole subtree at any depth from
  ONE paginated `ancestor` filter query, capped at `MAX_DESCENDANTS`, written to
  `descendants.json`. A list element embeds nothing, so status and type come from
  `_links.<key>.title`. The tree rules (closed over open at any depth, a subtree all
  closed, stale open descendants) **replace** the direct-child rules; a failed read
  falls back to them and says so. The model gets the tree to check the description's
  scope against the descendants' subjects — no per-descendant LLM call.
- **Judgement** — one read-only call **without the WP session**, so a check is
  independent of earlier chat turns. The answer is `Prompts::Auditor::HEALTH_CONTRACT`
  (`BEGIN HEALTH` … `END HEALTH`, `FINDING:`/`GAP:` lines), read by
  `Helpers.parse_health`: the END marker detects truncation (one retry, then a
  failure note), and a finding without evidence is dropped.

The reply is composed in Ruby (`OpenProject::HealthCheck#report`), for `#post_options`' reason,
and always lists **Not checked** — skipped attachments, an unreadable PR list or
status list, the model's own gaps — because silence about an input reads as "it is
fine". A **public** reply drops any finding whose evidence names an internal
comment's timestamp: the evidence is printed verbatim, so the prompt rule alone
is not enough. Like `create wp`, the handler answers its own failure.

**A chat answer can carry an ARTIFACT — a diagram or a long report — published as
a secret gist and linked from the comment.** Three surfaces offer one, and they are
deliberately **asymmetric**: a gh-agent PR reply (`Prompts::MERMAID_NOTE` in
`gh_reply`/`pr_review`) and a plan's Approach section (`Prompts::Planner.plan_skeleton`) are
**prompt-only**, because GitHub and gists render a ```mermaid fence themselves. Only
op-agent chat has machinery behind it.

**An artifact is markdown only.** A gist serves raw content as `text/plain`, so an
SVG is not a picture channel at all — a diagram is a mermaid fence inside the
markdown. That also means nothing opilot publishes can carry active content, which
is why there is no sanitizer here. **OpenProject does not render mermaid** (checked
in its CKEditor bundle), so the activity-tab comment carries the link and never the
picture — hence the prompt telling the writer not to say "see the diagram below".

**An artifact holds the WHOLE answer**, explanation and diagram in one document;
the comment is then two or three sentences plus the link. The first version said
only where the diagram goes, so a real run answered in full in the comment *and*
attached a flowchart of the same thing, and the reader read it twice.

**The artifact travels in the response text, and the runner writes it.** Chat holds
`Harness::TOOLS_READ` and `pi-guards.ts` confines writes to `/repos`, so the model
cannot write a file — and that read-only contract for prompt-injectable phases is
enforced in the guard, not in the prompt, so this is not a limitation to route
around. `Prompts::Advisor.artifact_block` states the `BEGIN ARTIFACT` … `END ARTIFACT` shape,
`Helpers.parse_artifacts` reads it, and `OpenProject::Agent#publish_artifacts` mirrors, caps and
publishes. The block sits at the **END** of the answer: everything shares one output
budget, so a cut-off response loses the artifact and keeps the comment. The parser
mirrors `.parse_work_packages` but inverts its failure rule — there one bad block
rejects the whole answer, because a work package can never be deleted; here a bad
block drops only itself and the reply is still posted. Caps live in the runner
(`OpenProject::Agent::MAX_ARTIFACTS`, `MAX_ARTIFACT_BYTES`), because a prompt limit drifts, and
the note naming what was published is composed in Ruby for `#post_options`' reason.

**It needs a contributor token AND `OPILOT_ALLOWED_OP_USER_IDS`**
(`OpenProject::Agent#artifacts_enabled?`), and the prompt block is omitted when either is
missing. The reason is **exfiltration, not permanence** — a gist can be deleted,
unlike a work package: a gist is readable by anyone holding the link, so without an
allowlist any user who can comment could make opilot lift an internal work
package's text onto `gist.github.com`. The accepted narrowing is that an artifact
asked for in an *internal* comment still lands on a link-readable gist; the
allowlist is the whole mitigation. The gate also guards the **parser**, not just
the prompt: with artifacts off the instructions were never given, so a
`BEGIN ARTIFACT` line is text the writer invented or quoted, and stripping it would
delete content from someone's reply.

**`:create_wp` (`@opilot create wp <what>`)** splits something out of the thread into
its own work package — `create wp for Rosanna's suggestion` — or, when the request
names several separate pieces of work, into **up to five at once**
(`OpenProject::CreateWp::MAX`), each declared a child of the thread or a peer beside it.
It is op-agent's **only non-comment write to OpenProject**,
and every guard on it stands on one fact: a work package can never be deleted (the
HTTP client has no DELETE verb anywhere), so nothing downstream can undo a wrong or
duplicate create.

- **It refuses outright without `OPILOT_ALLOWED_OP_USER_IDS`** (`OpenProject::CreateWp.enabled?`),
  said once per work package (`create_wp_refusal_noted_at`) and folded into the
  no-allowlist line of the startup banner, since "created nothing" and "cannot create
  anything" look identical in a log — only in that state, because a line confirming the
  normal state is noise on every start.
  With no allowlist every user who can comment could mint work packages without limit.
  The requirement also makes the allowlist gate *unconditional* for this command:
  `OpenProject::Pull#intent_from_comments` drops a non-allowlisted trigger whenever a list exists,
  so every create that reaches the handler is from a listed user.
- **Every work package it will create comes out of ONE LLM call, gated by
  `NEEDS_INFO`** (`Prompts::WpWriter.create_wp`, `OpenProject::CreateWp#write_work_packages`). When the request
  points at nothing in the thread, questions are the only acceptable answer. N answers
  cost the same one call as one, and a call per work package would not see the others —
  two of them could write the same suggestion, and the duplicate could not be deleted.
  An unreadable answer buys one retry — safe, because nothing is created yet — and
  then stops.
- **The answer is rigidly delimited: `ANSWER:`, then one `BEGIN WORK PACKAGE` …
  `END WORK PACKAGE` block each, carrying `SUBJECT:`, an optional `TYPE:` and an
  optional `LINK:`** (`Helpers.parse_work_packages`). The outer marker
  keeps the writer's deliberation as scratch (a leading sentinel made a real run
  spend its whole output limit getting ready to comply). The **end marker exists to
  detect truncation**: every block shares one output budget, so a cut-off last block
  is the real failure mode, and without it that half-written text would be created as
  a work package. One unclosed block rejects the whole answer. Marker lines inside a
  fenced code block are text — a description quotes the thread, and somebody will
  paste opilot's own answer into a comment (`PD::TasksFile` learned this with an
  example `##` heading).
- **The cap is stated in the prompt and enforced in the runner.** A prompt limit
  drifts; `CreateWp::MAX` does not. Over the cap nothing is created and there is no
  retry: the blocks read fine, so the problem is scope and a retry produces the same
  list.
- **It is idempotent on the trigger comment's timestamp** (`created_wps.json`, each
  record written the instant its POST returns 201, before the link and before the
  reply). `OpenProject::Intent` carries no comment id, and `comment_at` is the key
  `OpenProject::Pull#mark_acted` already de-dupes on; one comment now holds **several** records.
  A re-fired trigger re-reports every record it finds and creates nothing more —
  including after a *partial* create, where the ones that landed are the answer and
  the reader is told to ask for the rest on their own.
- **The project is the source work package's**, read from a *fresh* fetch: `item.json`
  caches no project, and its `"id"` may be semantic while the relations route takes
  only numeric ids. The type is one the project really offers (the draft names it, the
  runner matches it case-insensitively); with no match the type link is omitted and
  OpenProject assigns the project's own default.
- **`:add_work_packages` is checked before the LLM call**, on a second GET of the
  project — a work package carries only a link stub for its project, and
  `Helpers.create_wp_allowed?` reads the `createWorkPackage*` links the project
  resource renders only for a user who holds the permission.
- **Every drafted payload is preflighted through the create form, before the first
  POST** (`OpenProject::CreateWp#payloads_accepted?` → `#payload_accepted?` →
  `POST /api/v3/work_packages/form`). The form does not save, so preflighting the
  whole set first is the only atomic-ish gate there is, and one rejection abandons
  **all** of them: half a tree is worse than none when the halves cannot be deleted,
  the same rule `pd generate-wp` follows. A project can
  *require* custom fields, per project **and type**, so without this the command
  ends as a 422 in the log with the reader told nothing. The form runs the same
  `SetAttributesService` the create runs and does not save, so a payload it accepts
  is one the create accepts — and it answers **200 even for a payload it rejects**,
  which is why `_embedded.validationErrors` decides and the status code does not
  (`Clients::OpenProject::Response#validation_errors`).
  opilot **must not fill a required custom field itself**: the value carries
  business meaning only a person has, and the work package would be permanent. The
  fields are named back in the instance's own wording (naming *which* one was
  rejected when there are several), with the project's other types listed, and
  nothing is created. A form that answers anything else (403, a proxy's HTML) is not
  an answer about the payload, so the create proceeds and reports its own failure.
- **Child or peer is DECLARED per work package, never inferred.** Each block carries
  a `LINK:` line — `child` or `related` — and `Helpers::DEFAULT_WP_LINK` makes an
  absent or unrecognised value `related`. The difference is not cosmetic:
  OpenProject derives a parent's dates and progress from its children, so a `child`
  link *mutates the source work package*. That is right for "split this into three
  tasks" and wrong for "Rosanna's idea is separate work" — a distinction only the
  request itself carries, which is why the count does not decide it and why the
  default is the reversible direction (a person can re-parent a related work
  package; a wrong parent has already changed the source by the time they see it).
  One set may hold both shapes. `related` uses
  `Clients::OpenProject::Client#create_relation` (the per-work-package route — the global
  `/api/v3/relations` has no POST); the reply states each one's shape, because the
  reader cannot read it off the list.
- **The parent is set after the create, never in the payload, and falls back to
  `relates`.** Hierarchy needs `:manage_subtasks` — a **third** permission next to
  `:add_work_packages` and `:manage_work_package_relations` — so in the create
  payload a missing permission would kill the create itself; as a follow-up PATCH
  it costs only the shape of the link. Both shapes go through
  `Clients::OpenProject::Client#link_work_package` (`as: :parent` is a PATCH through
  `#update_work_package`, which handles the `lockVersion` retry). Every link is
  best-effort and never raised: a failure is reported and recorded
  (`related: false`) for the next ask to finish, because the work package exists
  and cannot be deleted. The new description also
  backlinks the source, which is what a reader sees when the link is the part that
  failed.
- **The declared shape is stored on each record (`link_wanted`).** Records are
  written per-201, so a batch of three where only the first lands leaves one record
  — anything that re-derived the shape later (from the set's size, say) would read
  that survivor as a peer and relate it permanently. `link` records what actually
  landed. A legacy record has neither field and reads as `relates`, which is what
  every record written before this got.
- **Nothing is posted on the new work package, and no reply names `@opilot`.** The poll
  filter searches comment *content*, and a new work package has no acted-state or
  cutoff under it. `OpenProject::Pull#own_comment?` now rejects any comment opilot authored, so
  this is belt-and-braces rather than the only guard — but it costs nothing, and a
  work package that cannot be deleted is the wrong place to lean on one check.
  Same reasoning as `OpenProject::Pull#note_refused_trigger`'s wording.
- **This handler answers its own failures**, unlike every other one (`#handle_and_ack`
  stays silent by design): a reader who asked for a work package waits for a link, and
  silence reads as a broken bot. The reply is composed in Ruby (`#created_note`,
  `#already_created_note`), for `#post_options`' reason: it states what actually
  happened — which links exist, which are children, which POST failed, which type the
  instance substituted — and a sentence the writer composed could drift from that.

### State on disk (`.opilot/` — gitignored)

Per-instance state is namespaced so a different `OPENPROJECT_URL` can't collide (WP
#42 on instance A ≠ #42 on B): work packages and saved filters live under
`work_packages/<op_host>/`. Upstream-PR state is keyed by `<owner>-<repo>/<number>`,
globally unique, so `pr_reviews/` is flat.

```
.opilot/
├── agent.lock/pid           # the running agent's HOST pid; present = an agent holds it
├── progress.txt             # pipe-delimited audit log
├── chomp.log                # full prompt/response log
├── usage.jsonl              # one record per LLM call: role, model, tokens, cost (pi's catalog price)
├── chat_session_id          # LLM session for the current `chat` REPL (reset each run)
├── work_packages/<op_host>/
│   ├── op_agent_scan.json      # op-agent's saved scan-window watermark
│   ├── resolved-ids.json       # `pd init` cache: project, type ids, statuses + isClosed
│   └── <wp_id>/
│       ├── item.json            # WP metadata + poll cache + acted_at + item_version
│       │                        #   + refusal_noted_at (the one allowlist note per WP)
│       │                        #   + create_wp_refusal_noted_at (the one `create wp` off note)
│       │                        #   + pictures[] (with created_at) / pictures_skipped[]
│       │                        #   + history[] (field changes, no comment text) and
│       │                        #     description_changed_at, for `health`
│       │                        #   + pictures_pending (an attachment read failed —
│       │                        #     suppresses the cache until a run finishes)
│       ├── pictures/            # every picture the WP shows, mirrored so the LLM can `read`
│       │                        #   one; <attachment-id>-<slug>.<ext>, pruned to match the WP
│       ├── related.json         # related WPs pulled in at plan time (light, with no
│       │                        #   mirror per WP, when the MCP tools are live)
│       ├── health.json          # the last health check's facts (OpenProject::HealthCheck#facts_for)
│       ├── descendants.json     # the subtree the last health check read (OpenProject::HealthCheck#descendants)
│       ├── plan.md              # implementation plan (shared across target repos)
│       ├── artifacts/<comment>/  # markdown a chat answer produced, keyed by the trigger's
│       │                        #   comment_at — the local copy of what was gisted
│       ├── options.json         # offered implementation options; present = waiting for a number
│       ├── created_wps.json     # WPs `create wp` made FROM this one, keyed by the trigger's
│       │                        #   comment_at (SEVERAL records per comment); `link_wanted` is
│       │                        #   the shape asked for (parent/relates), `link` what landed,
│       │                        #   `related` whether any link landed at all
│       ├── target_repos.json    # repo names from the plan's REPOS line
│       ├── target_base.json     # optional per-repo base overrides ({repo: base})
│       ├── gist_url.txt         # secret gist of plan.md, linked from every repo's PR
│       ├── session_id           # LLM session (plan + implement)
│       ├── chat_rules           # session id + digest of the chat rules it already holds;
│       │                        #   a match sends the short follow-up prompt instead
│       └── repos/<repo_name>/
│           ├── pr.md            # PR description (per-repo diff)
│           ├── pr_title.txt     # commit + PR title, label-free (written at commit time)
│           ├── pr_url.txt       # published PR URL
│           ├── pr.json          # PR-content cache, keyed by updated_at
│           ├── ci.json          # CI failure detail, keyed by head SHA
│           ├── gh_pr.json       # act-state: last_acted_comment_at, reply ids, ci_acted_sha,
│           │                    #   ci_quiet_sha, ci_attempts, ci_gave_up, pr_done
│           └── gh_session_id    # gh-agent's LLM session
├── pr_reviews/<owner>-<repo>/<number>/   # tracked upstream PR (opilot didn't open it)
│   └── pr.json / ci.json / gh_pr.json / gh_session_id
├── appsignal/<op_host>/<app_id>/<number>/   # `appsignal fix`
│   ├── incident.json        # metadata + request payload + backtrace, assembled
│   └── wp_id.txt            # the WP created from it; present = create nothing more
│                            #   (namespaced by op_host because THIS is the record
│                            #    that names a work package on one instance)
├── matrix/<host>/
│   ├── sync.json            # matrix-agent: next_batch + the last handled event ids
│   └── sessions/<root>      # one chat LLM session per Matrix thread
├── changes/ , openspec/     # `pd` state — see lib/opilot/pd/CLAUDE.md
├── repos/<repo_name>/       # this repo's standalone clone (mounted at /repos/<name>)
├── pi-agent/                # pi's config dir (settings.json/models.json seeded by
│                            #   server.js from pi-settings.json/pi-models.json, auth.json)
└── pi-sessions/             # pi session transcripts, keyed by --session <id>
```

### Harness container communication

Runner POSTs to `http://harness:47291` with headers:

- `X-Harness-Role` — **required**. The role the call is made as (`Helpers#llm`).
  `server.js` loads the same `prompts/*.yml` role files at boot (`loadRoles`, copied into
  the image by `Dockerfile.harness`) and refuses a missing role (400), an unknown
  one, a request with no tool grant — which would give pi its default tools,
  write included — and a grant the role does not allow (403): a role without
  `mcp` accepts only its base grant, a role with it accepts the base plus the
  `op_query`/`gh_query` variants. The runner still chooses both the role and the
  grant, so this does not stop a compromised runner; it stops a runner bug from
  sending a write grant under a read role.
- `X-Harness-Tools` — built by `Harness.tools_for`, which appends `op_query`
  then `gh_query` in that fixed order when each flag is on. `server.js`
  allowlists the resulting **eight exact strings** (`ALLOWED_TOOL_GRANTS`);
  exact-string matching on purpose, since per-tool membership would accept
  combinations nobody designed, and the `size` assertion in
  `test/js/models_json_test.js` makes adding one deliberate. The base is
  `"read,grep,find,ls,bash"` (planning/chat) or
  `"read,grep,find,ls,bash,write,edit"` (implementation), each with a `,op_query`
  variant sent only by the roles marked `mcp` when `Context#op_mcp?` is on
  — the other roles keep the plain grant regardless. `server.js` rejects any other
  grant, so its allowlist (`ALLOWED_TOOL_GRANTS`, four strings) must stay in
  sync with `TOOLS_READ`/`TOOLS_IMPL`/`TOOLS_READ_OP`/`TOOLS_IMPL_OP`.
- **Every call names a role** (`Helpers#llm`). A role is a YAML file,
  `lib/opilot/prompts/<name>.yml`: `tools` (`read`/`write`), `mcp` (whether the
  MCP tools join the grant), `model` (`heavy`/`light`) and `memory`
  (`session`/`none`), plus an optional `thinking` level that `server.js` passes as
  `--thinking` — only on a `memory: none` role, since a level change inside a
  session can drop the prompt cache, and the role's **charter** as a `charter: |` block. `lib/opilot/roles.rb` loads them strictly —
  an unknown key or value fails at boot — and a `memory: none` role given a
  `session_file` raises, so health's independence from chat is structural.

  **The charter is the system prompt** (`Prompts.charter`, sent by `Harness#run` as
  `X-Harness-System` on every call), followed by the role module's `SYSTEM_RULES`
  (`PLAIN_ENGLISH`, and `SEARCH_STOP_RULE` for the planner and the advisor) and
  then the rules the **grant** carries. A rule in the system prompt is sent once
  per call and never piles up in the session history:
  `READ_ONLY` for a read role, `WRITE_GRANT` (no commit, no command, and the
  `git rm`/`git clean` exception) for a write role. Derived, never pasted, so a
  prompt cannot state a grant its role does not hold — and no builder carries it.
  Every turn has it, a follow-up included, and a resumed session never keeps an
  earlier role's: plan → implement runs in one session, and its history used to
  hold `READ_ONLY` while the implementer worked. Shared prompt text lives in `prompts/_blocks/*.md`; the reason for each
  block stays on the Ruby constant that loads it, and compositions
  (`REPLY_CONTRACT` + `PLAIN_ENGLISH`) stay in Ruby.

  Tests: `roles_test.rb` pins every role's tuple, checks each against
  `ALLOWED_TOOL_GRANTS`, and fails if anything outside `helpers/pipeline.rb`/`harness.rb`
  calls `@harness.run` or names `Harness::TOOLS_*`; `prompts_test.rb` renders every
  builder and checks it carries no charter and no grant block, and that each role's
  system prompt holds its own grant block and never the other one. Roles that look alike but differ in grant (`pr_author` vs `pr_refresher`)
  stay two roles until someone decides to merge them.
- `X-Harness-Model` — one model per WP for every session-bound phase (`MODEL_HEAVY`),
  plus `MODEL_LIGHT` for stateless one-shots (a commit subject, a PR description) —
  always `<provider>/<model-id>` (`openrouter/anthropic/claude-sonnet-5.5`,
  `local/qwen2.5-coder:32b`), not bare Anthropic API ids. **The provider prefix
  selects which pi provider config `seedAgentDir()` writes.** Validated by
  format, not an allowlist — model choice grants no privilege. The format
  permits `:` because every Ollama tag carries one.
- `X-Harness-Session` — session ID, **chosen by the runner** (`Harness#run` mints a
  UUID when the session file is empty) and passed as pi's `--session-id`, which
  opens the session or creates it when absent. A lost session therefore just
  starts fresh under the same id. The file is written only once pi has started,
  because `session_resumable?` reads it as "the session already holds the plan".
  Omitted for a stateless call.
- `X-Harness-System` — **required**. The role's charter and grant rules
  (`Prompts.charter`), base64 because they span lines; `server.js` passes them as
  pi's `--append-system-prompt` and answers 400 without them.

`server.js` spawns `pi --mode json` (plus `--no-extensions -e /app/harness/pi-guards.ts`,
`--no-context-files`, `--no-approve`, `--offline`, and the tools/model/session
above), translates its JSON event stream into the assistant/result/session_id/exit
frame shapes harness.rb parses, and persists the session ID. It sets no `cwd`, so it
inherits `/repos`. See `translate()`'s comment in server.js for the full event-shape mapping.

A run is bounded **twice**, because "stuck" and "long" are different failures. The
tight bound is on **idle** time (`OPILOT_PI_IDLE_TIMEOUT_MIN`, default 5 min),
rearmed on every byte pi writes to stdout *or* stderr: a real implementation run
streams tool calls the whole way, so only a wedged run falls silent. Under it sits
an absolute ceiling (`OPILOT_PI_MAX_RUN_MIN`, default 45 min), which exists because
the server is serialized one-run-at-a-time — a run that never finishes blocks every
other tick's LLM call. A single total cap was the earlier design and it killed
productive multi-repo fixes for being big. SIGTERM escalates to SIGKILL after 10s,
or a pi that ignored it would hold the queue's `busy` flag forever. The exit frame
carries `timeout_kind` (`idle`/`max`) so the runner's error names which fired.

`Harness::READ_TIMEOUT` derives itself from those same two env vars (ceiling + one
idle window + slack) and must stay the **outer** bound: the server writes nothing
until a run starts, so a queued request sees a silent socket for the whole run ahead
of it, and a runner that gives up first turns a named timeout into a bare
`Net::ReadTimeout` — which `#http_stream` does not rescue.

### Required environment variables (`.env`)

| Variable | Purpose |
|----------|---------|
| `OPENPROJECT_URL` | OpenProject instance URL |
| `OPENPROJECT_TOKEN` | API token. Read access suffices for `op`/`chat` (except `op wp create`); agent mode needs write (to comment), plus `:add_work_packages` once `@opilot create wp` is enabled, `:manage_work_package_relations` for its backlink and `:manage_subtasks` to make several of them children of the source (without either link permission the work packages are still created, only unlinked — or related instead of parented); `pd` needs `:add_work_packages`. `health` reads linked PRs only with `:show_github_content` (without it, that input is listed as not checked) |
| `HARNESS_URL` | Optional; where the runner reaches the harness container (default `http://harness:47291`) |
| `OP_REPO_PATH` | Optional; local openproject checkout to seed that clone from. openproject-only — other repos are configured in `repos.json` |
| `GITHUB_CONTRIBUTOR_TOKEN` | The **contributor identity** — a bot account that is **not a collaborator on the canonical repos** (that lack of access is what enforces isolation). Classic token with `public_repo`, `workflow` (the lagging fork re-introduces upstream's `.github/workflows/*`, rejected without it) and `gist` (the plan gist and chat artifacts; both skipped if absent). Fine-grained tokens can't open fork→upstream PRs |
| `OPILOT_ALLOWED_OP_USER_IDS` | Comma-separated OpenProject user ids allowed to trigger agent mode (the number in `/users/<id>` — not emails, which a non-admin token can't read). Empty = unrestricted, which needs explicit confirmation — and **switches `@opilot create wp` off entirely**, since a work package can never be deleted |
| `OPILOT_ALLOWED_GH_USERS` | Comma-separated GitHub logins allowed to trigger `gh-agent`. Empty means anyone can trigger on opilot's own PRs — i.e. push code to the bot's branch — so the wizard demands confirmation |
| `OPILOT_TRACK_UPSTREAM_PRS` | Optional (`1`/`true`); also track registry upstreams' PRs for `@opilot` mentions (read-only answers). **Off by default** — the only source reaching outside opilot's own PRs. Also needs `OPILOT_ALLOWED_GH_USERS` |
| `MATRIX_HOMESERVER_URL` / `MATRIX_ACCESS_TOKEN` / `MATRIX_ROOM_ID` | Optional; all three switch on the Matrix chat interface. The URL is the client API address (not derived from the MXID); the room must be unencrypted and use its `!id`, not an alias |
| `OPILOT_ALLOWED_MATRIX_USERS` | Comma-separated Matrix user ids (`@you:server`) allowed to address opilot in the room — including `build` (a draft PR on the fork) and `create wp`. **Required** — the Matrix loop refuses to start without it |
| `OPILOT_OP_MCP` | Optional; grants the OpenProject MCP tools (the `op_query` token — live lookups via the instance's MCP server) to the plan/chat/gh-reply phases and starts the `mcp-gw` sidecar alongside the harness. **On by default** — set to `0`/`false`/`no`/`off` to disable. On an instance with no Enterprise MCP server the tools are simply absent, which is a normal, quiet state |
| `OPILOT_GH_MCP` | Optional; the switch for the **GitHub route** on `mcp-gw` and the GitHub MCP tools (the `gh_query` token), read on both sides (the gateway builds the route, the runner grants the tools via `Context#gh_mcp?`). **Off by default** — the opposite of `OPILOT_OP_MCP`, because GitHub is a **third party**: the same reasoning that keeps `OPILOT_TRACK_UPSTREAM_PRS` off while the operator's own instance is on. The route reaches **any public repository**, not only the registry's: a question about an external library is a normal use, the credential is the same one the runner already reads public GitHub with, and the read-only guarantee comes from the pinned `/readonly` path rather than from confinement |
| `OPILOT_GH_MCP_URL` | Optional; the GitHub MCP upstream (default `https://api.githubcopilot.com/mcp/readonly`). **`readonly` is in the PATH, not a header** — a live probe showed the path beats a hostile `X-MCP-Readonly: false`, while the same call without it exposes 38 tools of which 16 write. Point it at a locally run `github-mcp-server http` to pin the version |
| `OPILOT_MCP_GW_URL` | Optional; not meant to be hand-set — `./opilot` exports it (to `http://mcp-gw:47293`) for both the runner and the harness only when `mcp-gw` is actually running. Read by the runner for the startup tool-list check and by `server.js` as its own gate: empty means no MCP server is registered at all |
| `OPILOT_INFERENCE_URL` | Optional; the upstream inference-gw forwards to (default `https://openrouter.ai/api/v1`). Point it at any OpenAI-compatible server. Resolved, pinned and path-allowlisted once at boot. **`./opilot appsignal fix` reads the pinned address back via inference-gw's `GET /upstream` and refuses unless it is loopback, private or link-local** |
| `OPILOT_INFERENCE_KEY` | The key inference-gw presents upstream, if the upstream wants one. Lives only in inference-gw — never reaches the harness container. Required for OpenRouter; leave empty for a keyless self-hosted server |
| `OPILOT_INFERENCE_AUTH` | Optional; how the key is presented, as a `Header: value with {key}` template (default `Authorization: Bearer {key}`; Azure OpenAI needs `api-key: {key}`). inference-gw always deletes the inbound `Authorization` first, whatever this names |
| `OPILOT_MODEL_HEAVY` | Optional; overrides the heavy model used for every session-bound phase — plan, chat, implement (default `openrouter/anthropic/claude-sonnet-5.5`). **Its provider prefix decides whether pi gets `pi-models.json` (plus the pinned OpenRouter models) or a generated config** |
| `OPILOT_MODEL_LIGHT` | Optional; overrides the light model used for stateless one-shot passes — commit subject, PR description (default `openrouter/anthropic/claude-haiku-5.5`) |
| `OPILOT_MODEL_API` | Optional; the wire protocol for a generated provider — `openai-completions` (default), `openai-responses`, `anthropic-messages`, `google-generative-ai`. A different axis from the auth header: a native Anthropic or Google upstream needs both |
| `OPILOT_MODEL_CONTEXT_WINDOW` | Optional; context window for a self-hosted model. Omitted leaves pi's default |
| `OPILOT_MODEL_VISION` | Optional (`1`/`true`); says a **self-hosted** model can see pictures, so the generated provider config declares `input: ["text","image"]`. Only read for a generated config — pi's own catalog answers this for `openrouter/…` models. Off by default, and the failure it prevents is silent in both directions: unset, pi treats the model as text-only and drops every picture its `read` tool opens ("Current model does not support images"); set for a text-only server, the upstream rejects the request instead |
| `OPILOT_HARNESS_MEM` / `OPILOT_HARNESS_CPUS` | Optional; caps on the harness container (defaults `4g` / `2`, generous and unmeasured). Too low reads as an idle timeout, not an OOM — measure a real `dev commit` before tightening |
| `OPILOT_PD_PARENT_TYPE` | Optional; the WP type a `pd` change becomes (default `FEATURE`), resolved by name at `pd init` |
| `OPILOT_PD_CHILD_TYPE` | Optional; the type each `tasks.md` section becomes (default `IMPLEMENTATION`) |
| `OPILOT_PD_IMPLEMENTING_STATUS` | Optional; status set when `pd implement` starts (default `In progress`). Empty skips the transition; a missing name is reported, never fatal |
| `OPILOT_PD_IMPLEMENTED_STATUS` | Optional; status set once the draft PR is open (default `Developed`) |
| `APPSIGNAL_API_TOKEN` | Required by `./opilot appsignal`. A **personal** API token, and it has to be: the request payload is reachable only through the V2 tracing API, which a scoped MCP token cannot read — so a narrow token beside a broad one would buy nothing. It can read every app in the owner's organisations |
| `APPSIGNAL_APP_ID` | Required by `./opilot appsignal`. The 24-character app id, or its **name** — opilot resolves a name to its id, and refuses a name used in two environments rather than guess. Unset lists what the token can see. `--app` overrides it per run |
| `OPILOT_APPSIGNAL_PROJECT` | Optional; where `appsignal fix` creates the work package (identifier or numeric id). `--project` overrides it per run |
| `OPILOT_CI_MAX_ATTEMPTS` | Optional; how many times `gh-agent` chases one PR's CI before posting a "needs a human" note (default `5`) |
| `OPILOT_CI_IGNORE_CHECKS` | Optional; check names ignored when reading CI status (default `SaaS tests` — it needs secrets a fork PR can't access, so it always fails) |
| `OPILOT_PI_IDLE_TIMEOUT_MIN` | Optional; minutes one LLM run may produce **no output** before `server.js` kills it (default `5`). pi's own `httpIdleTimeoutMs` is set to 40% of it (at least a minute), so pi retries a stalled provider stream first |
| `OPILOT_PI_MAX_RUN_MIN` | Optional; absolute ceiling in minutes on one LLM run (default `45`). Raise for very large fixes — but the harness runs one call at a time, so this is also how long one run may block every other poll. Both values are read by the runner too (`Harness::READ_TIMEOUT`), so its socket timeout follows on its own |
