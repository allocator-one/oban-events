<p align="center">
  <img alt="oban events" src="assets/wordmark.svg" width="420">
</p>

<p align="center">
  Transactional events on the Oban you already run.
</p>

<p align="center">
  <a href="https://github.com/allocator-one/oban-events/actions/workflows/ci.yml"><img alt="CI" src="https://github.com/allocator-one/oban-events/actions/workflows/ci.yml/badge.svg"></a>
  <a href="https://hex.pm/packages/oban_events"><img alt="Hex version" src="https://img.shields.io/hexpm/v/oban_events?color=7C4DDB"></a>
  <a href="https://hexdocs.pm/oban_events"><img alt="Documentation" src="https://img.shields.io/badge/docs-hexdocs-5A6474"></a>
  <img alt="Elixir 1.17 or later" src="https://img.shields.io/badge/elixir-%E2%89%A5%201.17-5A6474">
</p>

ObanEvents lets one part of your app emit an event such as `:user_created` and any number of
handlers react to it: send the welcome email, update analytics, warm a cache. You emit the event in the same
database transaction as the change it describes, and every handler becomes its own
[Oban](https://github.com/oban-bg/oban) job. The event is saved with your data or not at all,
and each handler runs, retries and fails independently of the others.

There is no message broker to operate and no outbox table to build. ObanEvents needs only the
Oban instance and repo your app already has.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/flow-dark.svg">
    <img alt="Emitting inside a transaction saves one Oban job per handler in the same commit as your write; after the commit, Oban runs each handler with its own options" src="assets/flow-light.svg">
  </picture>
</p>

## Why ObanEvents

### Events commit or roll back with your data

Reacting to a change usually means doing two things: saving the change, and telling the rest of
the system about it. Done separately, one of them eventually happens without the other. Send a
PubSub message or start a `Task` after the commit, and a crash or a deploy in between loses the
event. Send it before the commit, and a rollback leaves the rest of the system reacting to a user
who was never created.

`emit/2` only inserts Oban jobs, so inside a transaction it is part of that transaction:

```elixir
Repo.transact(fn ->
  with {:ok, user} <- Repo.insert(changeset),
       {:ok, _jobs} <- Events.emit(:user_created, %{user_id: user.id, email: user.email}) do
    {:ok, user}
  end
end)
```

If the insert fails, nothing is emitted. If the commit succeeds, the jobs are committed with the
user row, and Oban runs them even if the node restarts immediately afterwards.

`Repo.transact/2` needs Ecto 3.13 or later. With `Repo.transaction/1`, a function returning
`{:error, reason}` is committed, so call `Repo.rollback/1` on errors instead.

### Add a handler without changing the code that emits the event

Which handlers run for which event is declared in one place. The code that emits
`:user_created` does not reference its handlers, so adding a new reaction is one line here and a new
module, with no change to `Accounts`:

```elixir
defmodule MyApp.Events do
  use ObanEvents, oban: MyApp.Oban

  @events %{
    user_created: [MyApp.EmailHandler, MyApp.AnalyticsHandler, MyApp.CacheHandler],
    order_placed: [MyApp.NotificationHandler]
  }
end
```

### Only the failing handler is retried

Each handler is a separate job. When the analytics service times out, Oban retries only the
analytics handler; the email handler is unaffected and nothing is rolled back. A handler that
still fails on its last attempt, by returning an error or raising, is passed to
`handle_exhausted/4`, where you can alert someone or keep the event for later.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/retries-dark.svg">
    <img alt="Each handler is its own Oban job: only the failing handler is retried, the others finish, and a handler that runs out of attempts reaches handle_exhausted/4" src="assets/retries-light.svg">
  </picture>
</p>

### Every handler is an Oban job you can tune

Because a handler is an ordinary Oban job, it takes any option `Oban.Job.new/2` does. Give the
welcome email its own priority and more retries, move analytics to a slower queue, delay a
reminder by a day:

```elixir
@events %{
  user_created: [
    {MyApp.EmailHandler, oban: [priority: 0, max_attempts: 5]},
    {MyApp.AnalyticsHandler, oban: [queue: :analytics]},
    {MyApp.ReminderHandler, oban: [schedule_in: {24, :hours}]}
  ]
}
```

The jobs show up in Oban Web, telemetry and your logs like every other job you run.

### Trace any event back to what caused it

Every event carries metadata for tracing and deduplication. `event_id`
identifies one emit, and passing it on as `causation_id` links the events a handler emits to the
event that caused them. A `correlation_id` groups everything that happened in one business
operation, and an `idempotency_key`, unique to each handler job, lets a handler that runs twice
do its work once.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/chain-dark.svg">
    <img alt="Each emit gets an event_id; passing it as causation_id links child events to their cause, and a shared correlation_id groups one business operation" src="assets/chain-light.svg">
  </picture>
</p>

### A malformed `@events` map fails the build

The `@events` map is checked when your code compiles: a missing map, a key that is not an atom or
a handler that is not a module stops the build. Emitting an event that is not registered raises
`ArgumentError` when `emit` is called, instead of being silently dropped.

## Installation

Add `oban_events` next to `oban` in `mix.exs`:

```elixir
def deps do
  [
    {:oban_events, "~> 1.2"},
    {:oban, "~> 2.17"}
  ]
end
```

ObanEvents uses your existing Oban instance and repo. Jobs go to the `:oban_events` queue
by default, so add it to your Oban config:

```elixir
config :my_app, Oban,
  repo: MyApp.Repo,
  queues: [default: 10, oban_events: 10]
```

## Quick start

**1. Define your events** and the handlers that react to each one:

```elixir
defmodule MyApp.Events do
  use ObanEvents,
    oban: {MyApp.Oban, queue: :oban_events, max_attempts: 3}

  @events %{
    user_created: [MyApp.EmailHandler, MyApp.AnalyticsHandler]
  }
end
```

**2. Write a handler.** It gets the event name and an `Event` with your data and its metadata:

```elixir
defmodule MyApp.EmailHandler do
  use ObanEvents.Handler

  @impl true
  def handle_event(:user_created, %Event{data: data, idempotency_key: key}) do
    MyApp.Mailer.deliver_welcome(data["email"], idempotency_key: key)
  end
end
```

A handler must return one of these:

- `:ok` or `{:ok, result}` when the work is done.
- `{:error, reason}` to have Oban retry.
- `{:snooze, seconds}` to run again later. A snooze doesn't cost the job one of its retries: from
  Oban 2.24.0 the attempt isn't counted, and before that Oban raises the job's `max_attempts` by
  one for each snooze instead.
- `{:cancel, reason}` to stop without retrying.

Any other return value is a mistake in the handler, and what happens depends on what it looks
like:

- **A bare `:error`, or a tuple that starts with `:error`** such as `{:error, :smtp, reason}`, is
  a failure and is retried. So is a snooze with a period Oban doesn't accept, such as
  `{:snooze, {5, :microseconds}}` (on Oban 2.21.0 and later), which Oban would otherwise record
  as completed.
- **Anything else**, such as `nil`, a struct or a list, is recorded as completed, with an error
  log naming the event, the handler and the value. It is not retried, because the work most
  likely succeeded and the value leaked out of the handler's last expression.
- **Oban's deprecated `:discard` and `{:discard, reason}`** are treated as `{:cancel, reason}`
  (`{:cancel, :discard}` for the bare atom), with a warning. Return `{:cancel, reason}` instead.

So end a handler with an explicit `:ok`, or match the result (`{:ok, _} = ...`). A handler that
ends with `Repo.insert!(...)` returns a struct, and one that ends with `Oban.insert_all(...)`
returns a list of jobs.

Data arrives with string keys, because Oban stores job arguments as JSON.

**3. Emit** from the code that makes the change, inside its transaction:

```elixir
Repo.transact(fn ->
  with {:ok, user} <- Repo.insert(changeset),
       {:ok, _jobs} <- MyApp.Events.emit(:user_created, %{user_id: user.id, email: user.email}) do
    {:ok, user}
  end
end)
```

## Guide

### Job options

`use ObanEvents` takes the Oban instance, or a tuple of the instance and default job options:

```elixir
use ObanEvents, oban: MyApp.Oban
use ObanEvents, oban: {MyApp.Oban, queue: :my_events, max_attempts: 5, priority: 1, tags: ["myapp"]}
```

`MyApp.Oban` is the instance's name: a module defined with `use Oban`, or the `:name` you gave
an instance started as `{Oban, name: MyApp.Oban, ...}`. Without `:oban`, the default instance
`Oban` is used.

| Option | Default |
|---|---|
| `queue` | `:oban_events` |
| `max_attempts` | `3` |
| `priority` | `2` (0 to 9, lower runs first) |
| `tags` | `[]` |

A handler written as `{Module, oban: [...]}` overrides these with any
[`Oban.Job.new/2`](https://hexdocs.pm/oban/Oban.Job.html) option, such as `scheduled_at`,
`schedule_in` or `meta`. The Oban instance itself is the same for every handler.
Options must go under `oban:`: a handler written as `{Module, priority: 0}` fails the build.

Job options are checked when your code compiles, the same way `Oban.Job.new/2` checks them, so a
misspelled option such as `max_atempts`, or a value Oban rejects such as `priority: 12`, fails the
build instead of the first `emit`. This applies both to `use ObanEvents` and to handler options.
So do job options given outside `oban:` (`use ObanEvents, queue: :my_events`) and `worker` or
`args`, which ObanEvents sets itself.

`unique` is accepted but does not deduplicate events. ObanEvents inserts its jobs with
`Oban.insert_all`, and Oban's open-source engines ignore `unique` there. The Smart engine in
Oban Pro does honour it, but each job's args carry a new `event_id` and `idempotency_key`, so
the default comparison of args never finds a match. To make a handler safe to run twice, use
the event's `idempotency_key` instead (see [Event metadata](#event-metadata)).

### Event metadata

```elixir
%Event{
  data: %{"user_id" => 123},
  event_id: "01933b7e-8a3f-7f6f-9e42-6c8f3a0b2d1e",
  idempotency_key: "01933b7e-9f2c-7a1b-8d4e-3c5f6a7b8c9d",
  causation_id: "01933b7e-7f4a-7c2d-9b3e-4d5f6a7b8c9d",
  correlation_id: "01933b7e-6e3b-7d5f-8c4e-5d6f7a8b9c0d"
}
```

| Field | Set by | Same for every handler? | Use it to |
|---|---|---|---|
| `data` | you | yes | carry the event's payload |
| `event_id` | ObanEvents (UUIDv7) | yes | identify one emit; pass it on as `causation_id` |
| `idempotency_key` | ObanEvents (UUIDv7) | no, one per handler job | make retries safe |
| `causation_id` | you, optional | yes | link an event to the one that caused it |
| `correlation_id` | you, optional | yes | group one business operation |

```elixir
def handle_event(:user_created, %Event{event_id: id, data: data}) do
  MyApp.Events.emit(:send_welcome_email, data, causation_id: id)
end
```

### Writing handlers that are safe to retry

Oban can run a job more than once: after a failure, a restart or a lost connection. Write each
handler so that running it twice has the same effect as running it once. The usual tools:

- **Upserts**: `Repo.insert(..., on_conflict: :nothing, conflict_target: :user_id)`.
- **An outbox row keyed by `idempotency_key`** for calls to outside services: insert the row in
  the handler, and let a separate worker deliver it.
- **Passing `idempotency_key` on** to services that accept one, such as payment providers.
- **Atomic updates** like `Repo.update_all(..., inc: [view_count: 1])` only where counting twice
  is acceptable.

Put everything a handler needs into the event, such as the old and new status, rather than
reading it back from the database later, when it may have changed. Event data must be JSON
serialisable: no structs that do not encode, PIDs, references or functions.

### When a handler runs out of attempts

When a handler still fails on its last attempt, by returning `{:error, reason}` or an error-like
value or by raising, ObanEvents logs a warning and calls `handle_exhausted/4` on your events
module. Override it to alert someone or keep the event:

```elixir
@impl true
def handle_exhausted(event_name, handler, %Event{} = event, error) do
  Sentry.capture_message("Event handler exhausted its attempts",
    extra: %{event: event_name, handler: handler, event_id: event.event_id, error: error}
  )
end
```

`handle_exhausted/4` is called on the last attempt whatever the failure. `error` is the
`reason` from `{:error, reason}`, `{:unexpected_return, value}` for `:error` or other error-like
returns and for a snooze with an invalid period, or the exception when the handler raises. A
throw or exit arrives wrapped in `Oban.CrashError`, as Oban records it.

### Renaming or removing a handler

Queued jobs store the handler's module name. Before renaming a handler, keep a module with the
old name that delegates to the new one until the old jobs have run; before removing one, keep a
stub whose `handle_event/2` returns `:ok`. Both can go once Oban Web shows no jobs left for them.
A job whose handler no longer exists fails like a crashing handler: Oban retries it, and on its
last attempt `handle_exhausted/4` receives an `UndefinedFunctionError`.

```elixir
defmodule MyApp.EmailHandler do
  @moduledoc false
  defdelegate handle_event(name, event), to: MyApp.Notifications.EmailHandler
end
```

### Testing

Test a handler on its own with `ObanEvents.Testing.perform_handler/4`:

```elixir
import ObanEvents.Testing

test "sends the welcome email" do
  assert :ok =
           perform_handler(MyApp.EmailHandler, :user_created, %{
             user_id: 123,
             email: "ann@example.com"
           })
end
```

It runs the handler as a job would: the data goes through JSON first, so the handler gets string
keys, and the test fails if the handler returns anything but a documented value. That catches a
handler whose last expression leaks, say, the struct from `Repo.insert!`. It takes the same
options as `build_event/2`, such as `correlation_id:`. `build_event/2` builds only the `Event`,
for when you want to call `handle_event/2` yourself. It sends the data through JSON too, so
`build_event(%{user_id: 123}).data` is `%{"user_id" => 123}`, and data that JSON can't encode
raises.

Check that code emits an event with `Oban.Testing`:

```elixir
assert_enqueued(
  worker: ObanEvents.DispatchWorker,
  args: %{"event_name" => "user_created", "handler_module" => "Elixir.MyApp.EmailHandler"}
)
```

Or run Oban with `testing: :inline` to execute handlers as soon as they are emitted.

### API

Every events module gets:

| Function | Returns |
|---|---|
| `emit(event, data, opts \\ [])` | `{:ok, [Oban.Job.t()]}`; raises `ArgumentError` for an unregistered event |
| `get_handlers!(event)` | the handlers registered for `event`, as written in `@events` |
| `all_events()` | every registered event name |
| `registered?(event)` | `true` or `false` |

### Troubleshooting

- **Nothing runs.** Check that the queue your handlers use (`:oban_events` by default) is in
  your Oban `queues` config.
- **Nothing is emitted.** Check `MyApp.Events.registered?(:user_created)`, and that the
  transaction around `emit` committed.
- **A handler keeps failing.** Its errors are logged and visible in Oban Web; set
  `Logger.configure(level: :debug)` to see every event as it is processed.

## Disclaimer

ObanEvents is an independent, community-built library and is not an official Oban project.

Built on [Oban](https://github.com/oban-bg/oban) by Parker Selbert.

## License

MIT. See [LICENSE](https://github.com/allocator-one/oban-events/blob/main/LICENSE).
