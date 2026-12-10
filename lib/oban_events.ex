defmodule ObanEvents do
  @moduledoc """
  Event handling with persistent, transactional async handlers via Oban.

  This module provides a complete event handling system that combines event registration,
  handler management, and async job dispatching in a single interface.

  ## Features

  - **Registry-based** - Compile-time event and handler registration
  - **Persistent** - Events survive restarts (stored in Oban's DB)
  - **Reliable** - Automatic retries on failure via Oban
  - **Async** - Non-blocking execution of handlers
  - **Transactional** - Works within database transactions for atomicity
  - **Observable** - Track event processing via Oban Web UI
  - **Type-safe** - Compile-time validation of events

  ## Usage

  Define your events in one module:

      defmodule MyApp.Events do
        use ObanEvents,
          oban: {MyApp.Oban, queue: :my_events, max_attempts: 5, priority: 1}

        @events %{
          user_created: [
            {MyApp.EmailHandler, oban: [priority: 0, max_attempts: 10]},
            MyApp.AnalyticsHandler
          ],
          user_updated: [MyApp.CacheHandler],
          order_placed: []
        }
      end

  Emit events (preferably within transactions):

      MyApp.Repo.transaction(fn ->
        with {:ok, user} <- MyApp.Repo.insert(changeset),
             {:ok, _jobs} <- MyApp.Events.emit(:user_created, %{
               user_id: user.id,
               email: user.email
             }) do
          {:ok, user}
        end
      end)

  ## Event flow

  1. `emit/2` or `emit/3` is called with an event name, data, and optional metadata
  2. Registry looks up all handlers for that event
  3. Oban jobs are created (one per handler)
  4. Jobs are persisted to the database within the transaction
  5. `DispatchWorker` processes each job asynchronously
  6. Each handler's `handle_event/2` callback is invoked

  ## Configuration options

  - `:oban` - Oban instance and configuration. The instance is its name: a
    `use Oban` module, or the `:name` of an instance started as
    `{Oban, name: MyApp.Oban, ...}`. Defaults to `Oban`. Can be:
    - Just the instance: `oban: MyApp.Oban` (uses all defaults)
    - Tuple with options: `oban: {MyApp.Oban, queue: :custom, max_attempts: 5, priority: 1, tags: ["myapp"]}`

  The options are evaluated in your module, so they can come from module
  attributes or function calls: `oban: {MyApp.Oban, @oban_opts}`.

  Default Oban options:
  - `queue`: `:oban_events`
  - `max_attempts`: `3`
  - `priority`: `2` (0-9, lower is higher priority)
  - `tags`: `[]`

  Per-handler options (override globals):
  - Handlers can be atoms (use defaults) or tuples with Oban options: `{Handler, oban: [priority: 0, max_attempts: 10, queue: :critical, tags: ["urgent"]]}`
  - `:oban` is the only handler option; any other key, such as `{Handler, priority: 0}`, fails compilation

  ## API

  Using this module provides:
  - `emit/2` and `emit/3` - Dispatch events to handlers via Oban jobs
  - `get_handlers!/1` - Get handlers for an event
  - `all_events/0` - List all registered events
  - `registered?/1` - Check if an event exists

  ## Handler implementation

  Create handlers by implementing the `ObanEvents.Handler` behaviour:

      defmodule MyApp.EmailHandler do
        use ObanEvents.Handler

        @impl true
        def handle_event(:user_created, %Event{data: data}) do
          %{"user_id" => user_id, "email" => email} = data
          # Send welcome email
          :ok
        end

        def handle_event(_event, %Event{}), do: :ok
      end
  """

  @doc """
  Emit an event.

  Creates Oban jobs for all registered handlers of the given event.
  Should be called within a transaction to ensure atomicity.

  Returns `{:ok, jobs}` on success. Raises `ArgumentError` if event is not registered.
  """
  @callback emit(atom(), map()) :: {:ok, [Oban.Job.t()]}
  @callback emit(atom(), map(), keyword()) :: {:ok, [Oban.Job.t()]}

  @doc """
  Called when an event handler exhausts all retry attempts.

  This callback is invoked after a handler has failed `max_attempts` times
  and Oban has discarded the job. The worker always logs a warning before
  calling this function.

  Override this function to add custom behavior like alerting, storing in
  a dead letter queue, or sending to an error tracking service.

  ## Parameters

  - `event_name` - The event that was being processed
  - `handler_module` - The handler that failed
  - `event` - The Event struct with all metadata
  - `error` - What went wrong on the last attempt: the `reason` from
    `{:error, reason}`, `{:unexpected_return, value}` for any other return
    value, or the exception if the handler raised. A throw or exit is
    wrapped in `Oban.CrashError`

  ## Examples

      @impl true
      def handle_exhausted(event_name, handler_module, event, error) do
        Sentry.capture_message("Event handler exhausted",
          extra: %{
            event: event_name,
            handler: handler_module,
            event_id: event.event_id,
            error: error
          }
        )
      end

  """
  @callback handle_exhausted(
              event_name :: atom(),
              handler_module :: module(),
              event :: ObanEvents.Event.t(),
              error :: term()
            ) :: term()

  # get_handlers!/1, all_events/0 and registered?/1 are callbacks of
  # ObanEvents.Registry, which every events module also implements

  @default_oban_opts [queue: :oban_events, max_attempts: 3, priority: 2, tags: []]

  # Turns the options given to `use ObanEvents` into the Oban instance and the
  # global job options. `:oban` can be an instance, `oban: MyApp.Oban`, or an
  # instance with options, `oban: {MyApp.Oban, queue: :custom, ...}`
  @doc false
  @spec __oban_config__(keyword()) :: {atom(), keyword()}
  def __oban_config__(opts) do
    {instance, oban_opts} =
      case Keyword.get(opts, :oban, Oban) do
        {instance, oban_opts} when is_atom(instance) and is_list(oban_opts) ->
          {instance, oban_opts}

        instance when is_atom(instance) ->
          {instance, []}

        other ->
          raise ArgumentError,
                "expected :oban to be an Oban instance or {instance, options}, got: " <>
                  inspect(other)
      end

    unless Keyword.keyword?(oban_opts) do
      raise ArgumentError,
            "expected the options in :oban to be a keyword list, got: #{inspect(oban_opts)}"
    end

    {instance, Keyword.merge(@default_oban_opts, oban_opts)}
  end

  defmacro __using__(opts) do
    quote do
      @behaviour ObanEvents
      use ObanEvents.Registry

      # The options are evaluated here, in the module being compiled, rather
      # than read from their source code in the macro, so module attributes
      # and other expressions work: `use ObanEvents, oban: {MyApp.Oban, @opts}`
      {oban_instance, oban_global_opts} = ObanEvents.__oban_config__(unquote(opts))

      # Oban instance (cannot be overridden per-handler)
      @oban_instance oban_instance

      # Global Oban job defaults (can be overridden per-handler)
      @oban_global_opts oban_global_opts

      @impl true
      def handle_exhausted(_event_name, _handler_module, _event, _error) do
        # Default no-op - worker already logs the failure
        :ok
      end

      defoverridable handle_exhausted: 4

      @before_compile ObanEvents
    end
  end

  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defmacro __before_compile__(_env) do
    quote do
      alias ObanEvents.{DispatchWorker, Event}

      @doc """
      Emit an event.

      Creates Oban jobs for all registered handlers of the given event.
      Should be called within a transaction to ensure atomicity.

      ## Return values

      - `{:ok, jobs}` - Successfully created Oban jobs (list of `Oban.Job` structs)

      ## Parameters

      - `event_name`: Atom representing the event (e.g., `:user_created`)
      - `data`: Map of event-specific data (atom or string keys both work, must be JSON-serializable)
      - `opts`: Keyword list of optional metadata (see below)

      ## Options

      - `:causation_id` - Event ID that caused this emit (for event chains)
      - `:correlation_id` - Group related events from the same business operation

      Any other option raises `ArgumentError`.

      ## Examples

          # Basic emit
          #{inspect(__MODULE__)}.emit(:user_created, %{user_id: 123})

          # Within a transaction (recommended)
          MyApp.Repo.transact(fn ->
            with {:ok, user} <- MyApp.Repo.insert(changeset),
                 {:ok, _jobs} <- #{inspect(__MODULE__)}.emit(:user_created, %{id: user.id}) do
              {:ok, user}
            end
          end)

          # Emit child event with causation
          def handle_event(:user_created, %Event{event_id: parent_id, data: data}) do
            #{inspect(__MODULE__)}.emit(:send_welcome_email, data, causation_id: parent_id)
          end

          # Group related events with correlation_id
          correlation_id = UUIDv7.generate()
          #{inspect(__MODULE__)}.emit(:order_placed, %{order_id: 1}, correlation_id: correlation_id)
          #{inspect(__MODULE__)}.emit(:payment_processed, %{order_id: 1}, correlation_id: correlation_id)

      Note: Handlers always receive an `ObanEvents.Event` struct, and `event.data`
      always has string keys regardless of how you emit.

      ## Errors

      Raises `ArgumentError` if the event is not registered, or if `opts`
      contains an unknown option.
      """
      @impl true
      @spec emit(atom(), map(), keyword()) :: {:ok, [Oban.Job.t()]}
      # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
      def emit(event_name, data, opts \\ []) when is_atom(event_name) and is_map(data) do
        handlers = get_handlers!(event_name)

        # Generate event_id once - shared by all handler jobs for this emit
        event_id = UUIDv7.generate()
        opts = Keyword.validate!(opts, [:causation_id, :correlation_id])
        causation_id = Keyword.get(opts, :causation_id)
        correlation_id = Keyword.get(opts, :correlation_id)

        jobs =
          Enum.flat_map(handlers, fn handler_spec ->
            # Parse handler - can be atom or {atom, opts}
            {handler_module, handler_opts} =
              case handler_spec do
                {module, opts} when is_atom(module) -> {module, opts}
                module when is_atom(module) -> {module, []}
              end

            # Merge per-handler oban options with global defaults
            job_opts = build_job_opts(handler_opts)

            [
              DispatchWorker.new(
                %{
                  event_name: Atom.to_string(event_name),
                  handler_module: Atom.to_string(handler_module),
                  events_module: Atom.to_string(__MODULE__),
                  data: data,
                  event_id: event_id,
                  idempotency_key: UUIDv7.generate(),
                  causation_id: causation_id,
                  correlation_id: correlation_id
                },
                job_opts
              )
            ]
          end)

        if jobs == [] do
          # No handlers registered, nothing to do
          {:ok, []}
        else
          # Insert all jobs in a single operation
          # If called within a transaction, these inserts are part of it
          # Oban.insert_all always returns a list of jobs. Pass the instance
          # name rather than calling it, so instances started by name only
          # work as well as `use Oban` modules
          {:ok, Oban.insert_all(@oban_instance, jobs)}
        end
      end

      # Extracts Oban job options from handler opts and merges with global defaults
      defp build_job_opts(handler_opts) do
        oban_opts = Keyword.get(handler_opts, :oban, [])

        # Merge per-handler opts on top of global defaults, allowing any Oban.Job.new option
        Keyword.merge(@oban_global_opts, oban_opts)
      end
    end
  end
end
