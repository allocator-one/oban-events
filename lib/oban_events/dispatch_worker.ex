defmodule ObanEvents.DispatchWorker do
  @moduledoc """
  Generic Oban worker that dispatches events to their handlers.

  This worker:
  1. Receives an event name, handler module, data, and idempotency key from job args
  2. Converts strings back to atoms safely
  3. Creates an Event struct with the data and idempotency key
  4. Calls the handler's `handle_event/2` callback
  5. Logs success/failure for observability

  ## Job arguments

  - `event_name`: String representation of the event name
  - `handler_module`: String representation of the handler module
  - `events_module`: String representation of the events module (for exhausted callback)
  - `data`: Map of event-specific data
  - `event_id`: UUIDv7 string identifying this emit (shared by all handlers)
  - `idempotency_key`: UUIDv7 string for deduplication (unique per job)
  - `causation_id`: Optional event ID that caused this emit
  - `correlation_id`: Optional ID grouping related events

  ## Configuration

  Queue, max_attempts, and priority are configured per events module
  when using `ObanEvents`. Jobs are created with these settings via
  `new/2` options.

  ## Observability

  All event processing is logged at DEBUG level for successful processing
  and ERROR level for failures and for return values a handler shouldn't
  have given. Check Oban Web UI for job history.
  """

  use Oban.Worker

  require Logger

  alias ObanEvents.Event

  # A bare :error, or a tuple that starts with :error, such as
  # {:error, :smtp, reason}
  defguardp is_error_like(value)
            when value == :error or
                   (is_tuple(value) and tuple_size(value) > 0 and elem(value, 0) == :error)

  # Oban's deprecated :discard or {:discard, reason}
  defguardp is_discard(value)
            when value == :discard or
                   (is_tuple(value) and tuple_size(value) == 2 and elem(value, 0) == :discard)

  @impl Oban.Worker
  def perform(
        %Oban.Job{
          args:
            %{
              "event_name" => event_name_string,
              "handler_module" => handler_module_string,
              "data" => data,
              "event_id" => event_id,
              "idempotency_key" => idempotency_key
            } = args
        } = job
      ) do
    # The atoms normally exist already, since emit wrote these strings from
    # them. After a deploy that renamed or removed a handler or event while
    # its jobs were queued, they may not, and the job must still fail the
    # usual way: the handler call raises UndefinedFunctionError, Oban retries
    # (a node running other code may pick it up), and handle_exhausted/4 runs
    # on the last attempt. String.to_existing_atom/1 would raise here instead,
    # skipping handle_exhausted/4. Only names emit once wrote can be created
    event_name = String.to_atom(event_name_string)
    handler_module = String.to_atom(handler_module_string)

    # Create Event struct with all metadata
    event_struct = %Event{
      data: data,
      event_id: event_id,
      idempotency_key: idempotency_key,
      causation_id: Map.get(args, "causation_id"),
      correlation_id: Map.get(args, "correlation_id")
    }

    Logger.debug("Processing event: #{event_name} with handler: #{inspect(handler_module)}")

    case call_handler(job, event_name, handler_module, event_struct) do
      :ok ->
        Logger.debug("Event processed successfully: #{event_name} by #{inspect(handler_module)}")
        :ok

      {:ok, result} ->
        Logger.debug(
          "Event processed successfully: #{event_name} by #{inspect(handler_module)}, result: #{inspect(result)}"
        )

        :ok

      {:error, reason} ->
        Logger.error(
          "Event handler failed: #{event_name} by #{inspect(handler_module)}, error: #{inspect(reason)}"
        )

        fail(job, event_name, handler_module, event_struct, reason)

      # Oban's own results, passed through so a handler can wait and retry
      # later without it costing a retry, or stop retrying for good
      {:snooze, _period} = snooze ->
        snooze(snooze, job, event_name, handler_module, event_struct)

      {:cancel, reason} = cancel ->
        Logger.warning(
          "Event cancelled: #{event_name} by #{inspect(handler_module)}, reason: #{inspect(reason)}"
        )

        cancel

      # Oban's deprecated way to stop retrying, which a handler may return
      # out of habit. It is cancelled as asked, but :discard itself is never
      # passed to Oban, so it keeps working when Oban drops it
      discard when is_discard(discard) ->
        discard_as_cancel(discard, event_name, handler_module)

      # Neither documented nor Oban's own. What looks like an error is one,
      # and anything else is most likely a value leaking out of the handler's
      # last expression, after work that succeeded
      other when is_error_like(other) ->
        fail_unexpected(job, event_name, handler_module, event_struct, other)

      other ->
        Logger.error(
          "Event handler returned unexpected value: #{inspect(other)} for #{event_name} by #{inspect(handler_module)}. " <>
            "It isn't an error, so the job is recorded as completed"
        )

        :ok
    end
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: args} = job) do
    Logger.error(
      "DispatchWorker received invalid job arguments: job_id=#{job.id}, args=#{inspect(args)}"
    )

    # Retrying cannot fix the arguments, so cancel instead of failing
    {:cancel,
     "Invalid job arguments: expected event_name, handler_module, data, event_id and idempotency_key"}
  end

  # Checks job options the way new/2 checks them when an event is emitted, so
  # events modules can reject bad options at compile time. :worker and :args
  # are set by ObanEvents: a :worker would send the jobs to another worker,
  # and :args would be silently replaced
  @doc false
  @spec validate_opts(keyword()) :: :ok | {:error, String.t()}
  def validate_opts(opts) do
    case opts |> Keyword.take([:worker, :args]) |> Keyword.keys() |> Enum.uniq() do
      [] ->
        changeset = new(%{}, opts)
        if changeset.valid?, do: :ok, else: {:error, format_errors(changeset)}

      reserved ->
        {:error, "#{inspect(reserved)} are set by ObanEvents and can't be given"}
    end
  end

  defp format_errors(changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(&fill_placeholders/1)
    |> Enum.flat_map(fn
      # Oban reports unknown options on :base, and their messages name the option
      {:base, messages} -> messages
      {field, messages} -> Enum.map(messages, &"#{field} #{&1}")
    end)
    |> Enum.join(", ")
  end

  # Fills in Ecto's placeholders, as in "must be less than %{number}"
  defp fill_placeholders({message, values}) do
    Enum.reduce(values, message, fn {key, value}, acc ->
      String.replace(acc, "%{#{key}}", fn _ -> placeholder_value(value) end)
    end)
  end

  defp placeholder_value(value) when is_binary(value) or is_number(value), do: to_string(value)
  defp placeholder_value(value), do: inspect(value)

  # Runs the handler. If it raises, throws or exits on the last attempt,
  # handle_exhausted/4 is called before the crash is re-raised, so Oban still
  # records the error and discards the job as usual. Throws and exits are
  # wrapped in Oban.CrashError, as Oban does, so the error is an exception
  defp call_handler(job, event_name, handler_module, event_struct) do
    handler_module.handle_event(event_name, event_struct)
  rescue
    exception ->
      if last_attempt?(job) do
        handle_exhausted(job.args, event_name, handler_module, event_struct, exception, job)
      end

      reraise exception, __STACKTRACE__
  catch
    kind, reason ->
      if last_attempt?(job) do
        error = Oban.CrashError.exception({kind, reason, __STACKTRACE__})
        handle_exhausted(job.args, event_name, handler_module, event_struct, error, job)
      end

      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp last_attempt?(job), do: job.attempt >= job.max_attempts

  # Oban only snoozes a job for a period its is_valid_period/1 guard accepts.
  # Given any other, such as {5, :microseconds} or -1, it records the job as
  # completed, so such a snooze is failed as an unexpected return instead.
  #
  # The guard is used rather than copied, so the check can't drift from
  # Oban's. Whether the installed Oban has it as documented API (2.21.0 and
  # later) is decided here, when ObanEvents is compiled. An older Oban gets
  # every snooze as is, and treats it as that version does.
  #
  # valid_snooze_period?/1 is public so that ObanEvents.Testing applies the
  # same check as the worker.
  #
  # The guard is used in a module of its own because `if` expands both of its
  # branches, and requiring Oban.Period fails to compile where it doesn't
  # exist. A module's body is only compiled when the module is defined
  if ObanEvents.SnoozeCheck.enabled?() do
    defmodule SnoozePeriod do
      @moduledoc false

      require Oban.Period

      @spec valid?(term()) :: boolean()
      def valid?(period) when Oban.Period.is_valid_period(period), do: true
      def valid?(_period), do: false
    end

    @doc false
    @spec valid_snooze_period?(term()) :: boolean()
    def valid_snooze_period?(period), do: __MODULE__.SnoozePeriod.valid?(period)

    defp snooze({:snooze, period} = snooze, job, event_name, handler_module, event_struct) do
      if valid_snooze_period?(period) do
        pass_snooze(snooze, event_name, handler_module)
      else
        fail_unexpected(job, event_name, handler_module, event_struct, snooze)
      end
    end
  else
    @doc false
    @spec valid_snooze_period?(term()) :: boolean()
    def valid_snooze_period?(_period), do: true

    defp snooze(snooze, _job, event_name, handler_module, _event_struct) do
      pass_snooze(snooze, event_name, handler_module)
    end
  end

  defp pass_snooze(snooze, event_name, handler_module) do
    Logger.debug("Event snoozed: #{event_name} by #{inspect(handler_module)}")
    snooze
  end

  defp discard_as_cancel(value, event_name, handler_module) do
    reason =
      case value do
        {:discard, reason} -> reason
        :discard -> :discard
      end

    Logger.warning(
      "Event handler returned #{inspect(value)} for #{event_name} by #{inspect(handler_module)}. " <>
        "It is treated as {:cancel, #{inspect(reason)}}. Oban deprecates :discard, " <>
        "so return {:cancel, reason} instead"
    )

    {:cancel, reason}
  end

  # Fails the job for an error-like return or a snooze Oban wouldn't accept,
  # so it is retried, not marked completed
  defp fail_unexpected(job, event_name, handler_module, event_struct, value) do
    Logger.error(
      "Event handler returned unexpected value: #{inspect(value)} for #{event_name} by #{inspect(handler_module)}"
    )

    fail(job, event_name, handler_module, event_struct, {:unexpected_return, value})
  end

  # Returns an error so Oban retries the job, or discards it on the last
  # attempt, in which case the events module's handle_exhausted/4 is called
  defp fail(job, event_name, handler_module, event_struct, reason) do
    if last_attempt?(job) do
      handle_exhausted(job.args, event_name, handler_module, event_struct, reason, job)
    end

    {:error, reason}
  end

  # Called when a handler exhausts all retry attempts
  defp handle_exhausted(args, event_name, handler_module, event_struct, error, job) do
    # Always log as a safety net
    Logger.warning("""
    Event handler exhausted all retry attempts.

    Event: #{inspect(event_name)}
    Handler: #{inspect(handler_module)}
    Event ID: #{event_struct.event_id}
    Job ID: #{job.id}
    Error: #{inspect(error)}
    """)

    # Call custom handler from events module
    module_string = args["events_module"]

    # Catch throws and exits as well as raises, so a crashing override can
    # neither replace the handler's error nor stop the job from being failed
    try do
      events_module = String.to_existing_atom(module_string)
      events_module.handle_exhausted(event_name, handler_module, event_struct, error)
    catch
      kind, reason ->
        Logger.error(
          "Failed to call custom handle_exhausted/4: " <>
            Exception.format(kind, reason, __STACKTRACE__) <>
            "Ensure #{module_string}.handle_exhausted/4 is defined correctly."
        )

        :ok
    end
  end
end
