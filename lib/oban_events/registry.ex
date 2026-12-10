defmodule ObanEvents.Registry do
  @moduledoc """
  Behaviour and macro for defining event registries.

  This module provides a macro that generates a registry mapping event names to handler modules.
  Each event can have multiple handlers, which are executed independently.

  See the [README](README.md) for architectural guidance and best practices.

  ## Defining events

  To create an events module, use the macro and define your events:

      defmodule MyApp.Events do
        use ObanEvents

        @events %{
          user_created: [
            MyApp.EmailHandler,
            MyApp.AnalyticsHandler
          ],
          user_updated: [
            MyApp.CacheHandler
          ]
        }
      end

  ## Adding new events

  1. Add the event to `@events` in your events module
  2. Create the handler module(s) implementing `ObanEvents.Handler`
  3. The system will automatically route events to handlers
  """

  @typedoc """
  A handler as written in `@events`: a module, or a module with options such
  as `{MyApp.EmailHandler, oban: [priority: 0]}`.
  """
  @type handler :: module() | {module(), keyword()}

  @doc """
  Get the handlers registered for a given event, as written in `@events`.

  Raises an error if the event is not registered.
  """
  @callback get_handlers!(atom()) :: [handler()]

  @doc """
  Get all registered event names.
  """
  @callback all_events() :: [atom()]

  @doc """
  Check if an event is registered.
  """
  @callback registered?(atom()) :: boolean()

  defmacro __using__(_opts) do
    quote do
      @behaviour ObanEvents.Registry

      Module.register_attribute(__MODULE__, :events, [])

      @before_compile ObanEvents.Registry
    end
  end

  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defmacro __before_compile__(env) do
    # Compile-time validation of @events
    events = Module.get_attribute(env.module, :events)

    # Validate @events exists
    unless events do
      raise CompileError,
        file: env.file,
        line: env.line,
        description:
          "Missing @events attribute in #{inspect(env.module)}. " <>
            "Please define @events as a map with event names (atoms) as keys and handler lists as values."
    end

    # Validate @events is a map
    unless is_map(events) do
      raise CompileError,
        file: env.file,
        line: env.line,
        description: "@events must be a map, got: #{inspect(events)}"
    end

    # Validate all keys are atoms
    non_atom_keys = events |> Map.keys() |> Enum.reject(&is_atom/1)

    unless Enum.empty?(non_atom_keys) do
      raise CompileError,
        file: env.file,
        line: env.line,
        description:
          "@events keys must be atoms (event names), found non-atom keys: #{inspect(non_atom_keys)}"
    end

    # Validate all values are lists
    non_list_values =
      events
      |> Enum.reject(fn {_key, value} -> is_list(value) end)
      |> Enum.map(fn {key, value} -> {key, value} end)

    unless Enum.empty?(non_list_values) do
      raise CompileError,
        file: env.file,
        line: env.line,
        description:
          "@events values must be lists of handler modules, found non-list values: #{inspect(non_list_values)}"
    end

    # Validate all handler modules are atoms or {atom, keyword} tuples
    invalid_handlers =
      events
      |> Enum.flat_map(fn {event, handlers} ->
        handlers
        |> Enum.reject(fn
          module when is_atom(module) -> true
          {module, opts} when is_atom(module) and is_list(opts) -> true
          _ -> false
        end)
        |> Enum.map(fn invalid -> {event, invalid} end)
      end)

    unless Enum.empty?(invalid_handlers) do
      raise CompileError,
        file: env.file,
        line: env.line,
        description:
          "@events must contain module names (atoms) or tuples like {Module, opts}, found invalid handlers: #{inspect(invalid_handlers)}"
    end

    validate_handler_options!(events, env)

    quote do
      @doc false
      def __events__, do: @events

      @doc """
      Get all handler modules registered for a given event.

      Raises an error if the event is not registered.

      Handlers are returned as written in `@events`: a module, or a module
      with options.

      ## Examples

          iex> MyApp.Events.get_handlers!(:user_created)
          [MyApp.EmailHandler, {MyApp.AnalyticsHandler, oban: [priority: 9]}]

          iex> MyApp.Events.get_handlers!(:unknown_event)
          ** (ArgumentError) Unknown event: :unknown_event. Known events: [:user_created, ...]
      """
      @spec get_handlers!(atom()) :: [ObanEvents.Registry.handler()]
      @impl true
      def get_handlers!(event_name) when is_atom(event_name) do
        case Map.fetch(@events, event_name) do
          {:ok, handlers} ->
            handlers

          :error ->
            raise ArgumentError, """
            Unknown event: #{inspect(event_name)}

            Known events: #{inspect(all_events())}

            To register this event, add it to @events in #{inspect(__MODULE__)}
            """
        end
      end

      @doc """
      Get all registered event names.

      Useful for documentation and debugging.

      ## Examples

          iex> MyApp.Events.all_events()
          [:user_created, :user_updated, ...]
      """
      @spec all_events() :: [atom()]
      @impl true
      def all_events do
        Map.keys(@events)
      end

      @doc """
      Check if an event is registered.

      Note: This only checks if the event exists, not if it has handlers.
      An event can be registered with an empty handler list.

      ## Examples

          iex> MyApp.Events.registered?(:user_created)
          true

          iex> MyApp.Events.registered?(:unknown_event)
          false
      """
      @spec registered?(atom()) :: boolean()
      @impl true
      def registered?(event_name) when is_atom(event_name) do
        Map.has_key?(@events, event_name)
      end
    end
  end

  # Handler options must be a keyword list whose only key is :oban, itself a
  # keyword list, so that {Handler, priority: 0} (missing oban:) fails the
  # build instead of having its options silently ignored
  defp validate_handler_options!(events, env) do
    invalid =
      for {event, handlers} <- events,
          {module, opts} <- handlers,
          not valid_handler_options?(opts),
          do: {event, module, opts}

    if invalid != [] do
      raise CompileError,
        file: env.file,
        line: env.line,
        description:
          "handler options must be a keyword list with only an :oban key, such as " <>
            "{Module, oban: [priority: 0]}, found: #{inspect(invalid)}"
    end

    validate_handler_oban_opts!(events, env)
  end

  # The Oban options themselves are checked the way Oban checks them when the
  # job is built, so a typo such as max_atempts fails the build instead of
  # the first emit
  defp validate_handler_oban_opts!(events, env) do
    invalid =
      for {event, handlers} <- events,
          {module, opts} <- handlers,
          {:error, reason} <- [ObanEvents.DispatchWorker.validate_opts(opts[:oban] || [])],
          do: "#{inspect(module)} in #{inspect(event)}: #{reason}"

    if invalid != [] do
      raise CompileError,
        file: env.file,
        line: env.line,
        description: "invalid handler options in :oban: " <> Enum.join(invalid, "; ")
    end
  end

  defp valid_handler_options?(opts) do
    Keyword.keyword?(opts) and Keyword.keys(opts) -- [:oban] == [] and
      Keyword.keyword?(Keyword.get(opts, :oban, []))
  end
end
