defmodule ObanEvents.Handler do
  @moduledoc """
  Behaviour for event handlers.

  Event handlers process events asynchronously via Oban workers.
  Each handler implements a single callback: `handle_event/2`.

  See the [README](README.md) for architectural guidance and best practices.

  ## Implementing a Handler

      defmodule MyApp.UserHandler do
        use ObanEvents.Handler

        @impl true
        def handle_event(:user_created, %Event{data: data, idempotency_key: key}) do
          %{"user_id" => user_id} = data

          # Use idempotency_key for outbox pattern
          OutboxEmail.insert(%{
            idempotency_key: key,
            user_id: user_id
          }, on_conflict: :nothing, conflict_target: :idempotency_key)

          :ok
        end
      end

  ## Return Values

  Handlers must return one of:
  - `:ok` - Event processed successfully
  - `{:ok, result}` - Event processed successfully with a result
  - `{:error, reason}` - Event processing failed (will trigger Oban retry)
  - `{:snooze, period}` - Run the job again after `period` seconds (or a
    period such as `{5, :minutes}`), as Oban's `{:snooze, period}` does.
    A snooze doesn't cost the job a retry: from Oban 2.24.0 the attempt
    isn't counted, and before that Oban raises `max_attempts` by one per
    snooze. `{:snooze, 0}` runs it again right away
  - `{:cancel, reason}` - Stop for good: Oban cancels the job without
    retrying it, and `handle_exhausted/4` is not called

  Any other return value is a mistake in the handler. What happens to the job
  depends on whether the value looks like an error:

  - **Error-like**: a bare `:error`, or a tuple that starts with `:error`,
    such as `{:error, :smtp, reason}`. The job fails and is retried, and on
    its last attempt `handle_exhausted/4` receives
    `{:unexpected_return, value}` as the error.
  - **Anything else**, such as `nil`, `false`, a struct or a list. The job is
    recorded as **completed**, an error is logged naming the event, the
    handler and the value, and `handle_exhausted/4` is not called. The work
    most likely succeeded and the value leaked out of the handler's last
    expression, so running it again would repeat the work.
  - **Oban's deprecated `:discard` and `{:discard, reason}`** are treated as
    `{:cancel, reason}` (`{:cancel, :discard}` for the bare atom), with a
    warning. Return `{:cancel, reason}` instead.

  A snooze whose period Oban doesn't accept, such as
  `{:snooze, {5, :microseconds}}` or `{:snooze, -1}`, counts as a failure too.
  Oban would record such a job as completed, so it fails with
  `{:unexpected_return, {:snooze, period}}` instead. The period is checked
  with `Oban.Period.is_valid_period/1`, which Oban has documented since
  2.21.0. On an older Oban the snooze is passed on unchecked.

  > #### End with an explicit return {: .tip}
  >
  > A handler returns the value of its last expression. One that ends with
  > `Repo.insert!(...)` returns a struct, and one that ends with
  > `Oban.insert_all(...)` returns a list of jobs. End with `:ok`, or match
  > the result so that a failure can't pass unnoticed:
  >
  >     def handle_event(:user_created, %Event{data: data}) do
  >       {:ok, _email} = Mailer.deliver_welcome(data["email"])
  >       :ok
  >     end

  ## Error Handling

  If a handler returns `{:error, reason}` or an error-like value, or raises
  an exception, Oban will automatically retry the job according to the
  worker's retry configuration. On the last attempt, the events module's
  `handle_exhausted/4` is called in each of these cases.

  ## Event Metadata

  Handlers receive an `ObanEvents.Event` struct with these fields:

  - **data** - Your event data (map with string keys)
  - **event_id** - Unique ID for this emit (shared by all handlers)
  - **idempotency_key** - Unique per job (for deduplication)
  - **causation_id** - Optional parent event_id (for event chains)
  - **correlation_id** - Optional business operation grouping

  See `ObanEvents.Event` documentation for detailed explanations of each field.

  ## Best Practices

  1. Keep handlers focused on a single concern
  2. Make handlers idempotent using `idempotency_key`
  3. Use `event_id` as `causation_id` when emitting child events
  4. Use `correlation_id` to group related business operations
  5. Log important actions for debugging
  6. Return `{:error, reason}` for failures a retry may fix, and
     `{:cancel, reason}` for ones it can't, rather than `:ok`, which records
     the job as completed
  """

  alias ObanEvents.Event

  # Oban's own type where the installed Oban documents it (2.21.0 and later),
  # so the units can't drift from Oban's. The condition is the one the worker
  # uses to decide whether to check a snooze's period.
  #
  # non_neg_integer() is added because Oban.Period.t() starts at 1, while
  # Oban's is_valid_period/1 guard accepts 0 and snoozes for it. With
  # Oban.Period.t() alone, dialyzer would report a handler returning
  # {:snooze, 0} as breaking the callback. Oban.Worker.result() adds 0 the
  # same way from Oban 2.24.3, but Oban.Period.t() itself still starts at 1.
  # See oban-bg/oban#1539
  if ObanEvents.SnoozeCheck.enabled?() do
    @typedoc """
    How long to snooze for: seconds, where `0` runs the job again right away,
    or a `t:Oban.Period.t/0` tuple such as `{5, :minutes}`.

    `t:Oban.Period.t/0` on its own leaves out `0`, which Oban accepts
    ([oban-bg/oban#1539](https://github.com/oban-bg/oban/issues/1539)).
    From Oban 2.24.3 its worker result type, `t:Oban.Worker.result/0`,
    accepts `0` too, by the same union as here. `t:Oban.Period.t/0` still
    starts at 1, so the union is needed on every Oban version. On Oban older
    than 2.21.0 this type is looser, because the period isn't checked there.
    """
    @type snooze_period :: non_neg_integer() | Oban.Period.t()
  else
    @typedoc """
    How long to snooze for: seconds, where `0` runs the job again right away,
    or a tuple such as `{5, :minutes}` where the installed Oban takes one.

    On Oban 2.21.0 and later this type is
    `non_neg_integer() | Oban.Period.t()`.
    """
    @type snooze_period :: non_neg_integer() | {pos_integer(), atom()}
  end

  @doc """
  Handle an event.

  Receives the event name (atom) and an Event struct containing the event data
  and metadata for tracing, deduplication, and correlation.

  ## Parameters

  - `event_name`: Atom representing the event (e.g., `:user_created`)
  - `event`: `ObanEvents.Event` struct with data and metadata fields

  ## Return Values

  A handler must return one of:

  - `:ok` | `{:ok, any()}` - Success
  - `{:error, any()}` - Failure (will trigger retry)
  - `{:snooze, period}` - Run again after a delay. A period Oban doesn't
    accept counts as a failure
  - `{:cancel, any()}` - Cancel the job without retrying

  Any other return value is handled by what it looks like:

  - A bare `:error`, or a tuple that starts with `:error`, such as
    `{:error, :smtp, reason}`, is a failure. The job is retried, and on its
    last attempt `handle_exhausted/4` receives `{:unexpected_return, value}`.
  - Anything else, such as `nil`, a struct or a list, is recorded as
    completed with an error log that names the event, the handler and the
    value. The job is not retried and `handle_exhausted/4` is not called.
  - Oban's deprecated `:discard` and `{:discard, reason}` are treated as
    `{:cancel, reason}`, with a warning. Return `{:cancel, reason}` instead.

  End a handler with an explicit `:ok`, or match the result
  (`{:ok, _} = ...`), so that the value of a last expression such as
  `Repo.insert!(...)` or `Oban.insert_all(...)` doesn't become its return.
  """
  @callback handle_event(event_name :: atom(), event :: Event.t()) ::
              :ok
              | {:ok, any()}
              | {:error, any()}
              | {:snooze, snooze_period()}
              | {:cancel, any()}

  @doc false
  defmacro __using__(_opts) do
    quote do
      @behaviour ObanEvents.Handler
      alias ObanEvents.Event
    end
  end
end
