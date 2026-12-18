defmodule ObanEventsTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias ObanEvents.DispatchWorker

  # Test handler module
  defmodule TestHandler do
    @moduledoc false
    use ObanEvents.Handler

    @impl true
    def handle_event(_event, %Event{}), do: :ok
  end

  # Handlers that send the Event they receive to the test process, which is
  # where Oban's inline mode runs the job
  defmodule ReportingHandler do
    @moduledoc false
    use ObanEvents.Handler

    @impl true
    def handle_event(event_name, %Event{} = event) do
      send(self(), {:handled, __MODULE__, event_name, event})
      :ok
    end
  end

  defmodule SecondReportingHandler do
    @moduledoc false
    use ObanEvents.Handler

    @impl true
    def handle_event(event_name, %Event{} = event) do
      send(self(), {:handled, __MODULE__, event_name, event})
      :ok
    end
  end

  # Test events module with handlers registered (uses defaults)
  defmodule TestEvents do
    @moduledoc false
    use ObanEvents

    alias ObanEventsTest.{ReportingHandler, SecondReportingHandler, TestHandler}

    @events %{
      investment_status_changed: [TestHandler],
      investment_reported: [ReportingHandler, SecondReportingHandler],
      investment_created: [TestHandler],
      investment_cancelled: [],
      portfolio_company_added: [],
      portfolio_company_removed: [],
      portfolio_fund_added: [],
      portfolio_fund_removed: []
    }
  end

  # Test events module with custom configuration including extra Oban opts
  defmodule CustomConfigEvents do
    @moduledoc false
    use ObanEvents,
      oban:
        {Oban,
         queue: :custom_queue,
         max_attempts: 10,
         priority: 0,
         tags: ["custom"],
         meta: %{"global" => "metadata"}}

    @events %{
      test_event: [ObanEventsTest.TestHandler]
    }
  end

  # Test events module with per-handler options
  defmodule PerHandlerOptionsEvents do
    @moduledoc false
    use ObanEvents

    @events %{
      multi_handler_event: [
        {TestHandler, oban: [priority: 0, max_attempts: 5, tags: ["critical"]]},
        {TestHandler, oban: [queue: :low_priority, priority: 3]},
        TestHandler
      ]
    }
  end

  # Test events module whose Oban options come from a module attribute
  defmodule AttributeConfigEvents do
    @moduledoc false
    @oban_config {Oban, queue: :from_attribute, priority: 7}
    use ObanEvents, oban: @oban_config

    @events %{
      test_event: [ObanEventsTest.TestHandler]
    }
  end

  # Test events module using an Oban instance that has a name but no module
  defmodule NamedInstanceEvents do
    @moduledoc false
    use ObanEvents, oban: {ObanEvents.Test.NamedOban, queue: :named}

    @events %{
      test_event: [ObanEventsTest.TestHandler]
    }
  end

  describe "emit/2" do
    test "creates Oban jobs for registered event handlers" do
      event_data = %{
        "investment_id" => Ecto.UUID.generate(),
        "account_id" => Ecto.UUID.generate(),
        "old_status" => "pending",
        "new_status" => "active_closed"
      }

      # emit/2 now returns {:ok, jobs} consistently in test and production
      assert {:ok, jobs} = TestEvents.emit(:investment_status_changed, event_data)
      assert length(jobs) == 1

      # Verify job was executed with correct data
      [job] = jobs
      assert job.worker == "ObanEvents.DispatchWorker"
      assert job.state == "completed"
      assert job.args["event_name"] == "investment_status_changed"
      assert job.args["handler_module"] == "Elixir.ObanEventsTest.TestHandler"
      assert job.args["data"] == event_data
    end

    test "creates one job per handler, sharing the event_id but not the idempotency_key" do
      event_data = %{"investment_id" => Ecto.UUID.generate()}

      assert {:ok, [job1, job2]} = TestEvents.emit(:investment_reported, event_data)
      assert job1.args["handler_module"] == "Elixir.ObanEventsTest.ReportingHandler"
      assert job2.args["handler_module"] == "Elixir.ObanEventsTest.SecondReportingHandler"
      assert job1.state == "completed"
      assert job2.state == "completed"

      assert_received {:handled, ReportingHandler, :investment_reported, event1}
      assert_received {:handled, SecondReportingHandler, :investment_reported, event2}

      assert event1.data == event_data
      assert event2.data == event_data
      assert event1.event_id == event2.event_id
      assert event1.idempotency_key != event2.idempotency_key
      assert event1.causation_id == nil
      assert event1.correlation_id == nil
    end

    test "passes causation_id and correlation_id to every handler's Event" do
      assert {:ok, [_job1, _job2]} =
               TestEvents.emit(:investment_reported, %{},
                 causation_id: "parent-event-id",
                 correlation_id: "operation-id"
               )

      assert_received {:handled, ReportingHandler, _, event1}
      assert_received {:handled, SecondReportingHandler, _, event2}

      for event <- [event1, event2] do
        assert event.causation_id == "parent-event-id"
        assert event.correlation_id == "operation-id"
      end
    end

    test "returns {:ok, []} and inserts nothing for an event with no handlers" do
      assert {:ok, []} = TestEvents.emit(:investment_cancelled, %{"test" => "data"})
      refute_received {:handled, _, _, _}
    end

    test "raises ArgumentError for unregistered events" do
      assert_raise ArgumentError, ~r/Unknown event: :unknown_event/, fn ->
        TestEvents.emit(:unknown_event, %{"data" => "value"})
      end
    end

    test "applies global Oban options including extra options like meta" do
      assert {:ok, [job]} = CustomConfigEvents.emit(:test_event, %{"test" => "data"})

      # Verify core options
      assert job.queue == "custom_queue"
      assert job.max_attempts == 10
      assert job.priority == 0
      assert job.tags == ["custom"]

      # Verify extra options are passed through from global config
      assert job.meta == %{"global" => "metadata"}
    end

    test "generates no helper functions that clash with the events module's own" do
      [{module, _}] =
        Code.compile_string("""
        defmodule OwnBuildJobOptsEvents do
          use ObanEvents
          @events %{test_event: [ObanEventsTest.TestHandler]}

          def build_job_opts(opts), do: {:mine, opts}
        end
        """)

      assert module.build_job_opts([]) == {:mine, []}
      assert {:ok, [_job]} = module.emit(:test_event, %{"test" => "data"})
    end

    test "takes Oban options from a module attribute" do
      assert {:ok, [job]} = AttributeConfigEvents.emit(:test_event, %{"test" => "data"})
      assert job.queue == "from_attribute"
      assert job.priority == 7
    end

    test "raises at compile time when :oban is not an instance or {instance, options}" do
      assert_raise ArgumentError, ~r/expected :oban to be an Oban instance/, fn ->
        Code.compile_string("""
        defmodule BadObanOptionEvents do
          use ObanEvents, oban: "MyApp.Oban"
          @events %{test_event: [ObanEventsTest.TestHandler]}
        end
        """)
      end
    end

    test "inserts through an Oban instance started by name only" do
      assert {:ok, [job]} = NamedInstanceEvents.emit(:test_event, %{"test" => "data"})

      assert job.state == "completed"
      assert job.queue == "named"
    end

    # Note: Transaction behavior (emit within Ecto.Repo.transaction, rollback, etc.)
    # should be tested in the consuming application with its specific Repo setup.
    # ObanEvents.emit/2 uses Oban.insert_all which participates in the current
    # transaction if one exists, but we don't test that here since this library
    # doesn't provide its own Repo.

    test "requires event_name to be an atom" do
      assert_raise FunctionClauseError, fn ->
        TestEvents.emit("string_event", %{})
      end
    end

    test "requires data to be a map" do
      assert_raise FunctionClauseError, fn ->
        TestEvents.emit(:event_name, "not a map")
      end
    end

    test "raises on unknown options instead of ignoring them" do
      assert_raise ArgumentError, ~r/unknown keys \[:correlation\]/, fn ->
        TestEvents.emit(:investment_created, %{}, correlation: "abc")
      end
    end
  end

  describe "configuration" do
    test "uses default configuration when not specified" do
      assert {:ok, jobs} = TestEvents.emit(:investment_created, %{"test" => "data"})

      [job] = jobs
      # Defaults: queue: :oban_events, max_attempts: 3, priority: 2
      assert job.queue == "oban_events"
      assert job.max_attempts == 3
      assert job.priority == 2
    end

    test "uses custom configuration when specified" do
      assert {:ok, jobs} = CustomConfigEvents.emit(:test_event, %{"test" => "data"})

      [job] = jobs
      # Custom: queue: :custom_queue, max_attempts: 10, priority: 0, tags: ["custom"]
      assert job.queue == "custom_queue"
      assert job.max_attempts == 10
      assert job.priority == 0
      assert job.tags == ["custom"]
    end

    test "per-handler options override global defaults" do
      assert {:ok, jobs} =
               PerHandlerOptionsEvents.emit(:multi_handler_event, %{"test" => "data"})

      assert length(jobs) == 3

      [job1, job2, job3] = jobs

      # First handler: custom priority, max_attempts, and tags
      assert job1.priority == 0
      assert job1.max_attempts == 5
      assert job1.tags == ["critical"]
      # Uses global default
      assert job1.queue == "oban_events"

      # Second handler: custom queue and priority
      assert job2.queue == "low_priority"
      assert job2.priority == 3
      # Uses global default
      assert job2.max_attempts == 3
      # Uses global default
      assert job2.tags == []

      # Third handler: all defaults
      assert job3.queue == "oban_events"
      assert job3.priority == 2
      assert job3.max_attempts == 3
      assert job3.tags == []
    end

    test "passes through any Oban option, not just the core ones" do
      defmodule EventsWithExtraOpts do
        use ObanEvents, oban: {Oban, queue: :default, meta: %{"global" => "value"}}

        @events %{
          delayed_event: [
            {ObanEventsTest.TestHandler, oban: [schedule_in: 60, meta: %{"source" => "test"}]}
          ]
        }
      end

      # Inline mode runs every job at once and sets scheduled_at to the current
      # time, so store the job instead and check the delay it was given
      job =
        Oban.Testing.with_testing_mode(:manual, fn ->
          {:ok, [job]} = EventsWithExtraOpts.emit(:delayed_event, %{"test" => "data"})
          job
        end)

      # Verify core options work
      assert job.queue == "default"

      # Per-handler meta overrides global meta
      assert job.meta == %{"source" => "test"}

      # schedule_in was applied: the job waits about a minute instead of running
      assert job.state == "scheduled"
      assert_in_delta DateTime.diff(job.scheduled_at, DateTime.utc_now()), 60, 5
    end
  end

  describe "compile-time checks of use options" do
    defp compile_events(use_opts) do
      Code.compile_string("""
      defmodule ObanEventsTest.Compiled#{System.unique_integer([:positive])} do
        use ObanEvents#{use_opts}
        @events %{test_event: [ObanEventsTest.TestHandler]}
      end
      """)
    end

    test "rejects job options given outside :oban" do
      assert_raise ArgumentError,
                   ~r/unknown options \[:queue, :max_attempts\] for use ObanEvents.*oban: \{Oban, queue: :custom\}/,
                   fn -> compile_events(", queue: :custom, max_attempts: 5") end
    end

    test "rejects options that aren't a keyword list" do
      assert_raise ArgumentError,
                   ~r/expected the options to use ObanEvents to be a keyword list, got: :foo$/,
                   fn -> compile_events(", :foo") end
    end

    test "rejects nil, true and false as the Oban instance" do
      for {source, got} <- [
            {"nil", "nil"},
            {"true", "true"},
            {"false", "false"},
            {"{nil, []}", "nil"}
          ] do
        assert_raise ArgumentError,
                     ~r/expected :oban to be an Oban instance or \{instance, options\}, got: #{got}$/,
                     fn -> compile_events(", oban: #{source}") end
      end
    end

    test "rejects a misspelled Oban option" do
      assert_raise ArgumentError,
                   ~r/invalid options in :oban: unknown option :max_atempts provided/,
                   fn -> compile_events(", oban: {Oban, max_atempts: 5}") end
    end

    test "rejects an invalid Oban option value" do
      assert_raise ArgumentError,
                   ~r/invalid options in :oban: priority must be less than 10/,
                   fn -> compile_events(", oban: {Oban, priority: 12}") end
    end

    test "rejects :worker and :args, which ObanEvents sets itself" do
      assert_raise ArgumentError,
                   ~r/invalid options in :oban: \[:worker, :args\] are set by ObanEvents/,
                   fn -> compile_events(", oban: {Oban, worker: Foo, args: %{}, worker: Bar}") end
    end

    test "accepts options Oban only takes when the job is built, such as schedule_in" do
      assert [{_module, _bytecode}] =
               compile_events(", oban: {Oban, schedule_in: 60, meta: %{\"a\" => 1}}")
    end
  end

  describe "handle_exhausted/4" do
    # Failing handler for testing exhausted callback
    defmodule FailingHandler do
      @moduledoc false
      use ObanEvents.Handler

      @impl true
      def handle_event(_event, %Event{}) do
        {:error, :always_fails}
      end
    end

    # Handler that signals failure with a bare :error instead of {:error, reason}
    defmodule BareErrorHandler do
      @moduledoc false
      use ObanEvents.Handler

      @impl true
      def handle_event(_event, %Event{}), do: :error
    end

    # Handler that signals failure with a tuple that isn't {:error, reason}
    defmodule ErrorTripleHandler do
      @moduledoc false
      use ObanEvents.Handler

      @impl true
      def handle_event(_event, %Event{}), do: {:error, :smtp, :timeout}
    end

    # Handlers whose last expression leaks a value that isn't an error
    defmodule NilHandler do
      @moduledoc false
      use ObanEvents.Handler

      @impl true
      def handle_event(_event, %Event{}), do: nil
    end

    defmodule StructHandler do
      @moduledoc false
      use ObanEvents.Handler

      @impl true
      def handle_event(_event, %Event{}), do: %Oban.Job{id: 1}
    end

    defmodule ListHandler do
      @moduledoc false
      use ObanEvents.Handler

      @impl true
      def handle_event(_event, %Event{}), do: [%Oban.Job{id: 1}, %Oban.Job{id: 2}]
    end

    # Handlers that return Oban's deprecated :discard, which is cancelled
    defmodule DiscardHandler do
      @moduledoc false
      use ObanEvents.Handler

      @impl true
      def handle_event(_event, %Event{}), do: {:discard, :not_wanted}
    end

    defmodule BareDiscardHandler do
      @moduledoc false
      use ObanEvents.Handler

      @impl true
      def handle_event(_event, %Event{}), do: :discard
    end

    # Handlers that snooze: for a period Oban accepts, and for two it doesn't
    defmodule SnoozingHandler do
      @moduledoc false
      use ObanEvents.Handler

      @impl true
      def handle_event(_event, %Event{}), do: {:snooze, {5, :minutes}}
    end

    # Oban snoozes for 0 seconds, though Oban.Period.t() starts at 1
    defmodule ZeroSnoozeHandler do
      @moduledoc false
      use ObanEvents.Handler

      @impl true
      def handle_event(_event, %Event{}), do: {:snooze, 0}
    end

    defmodule BadUnitSnoozeHandler do
      @moduledoc false
      use ObanEvents.Handler

      @impl true
      def handle_event(_event, %Event{}), do: {:snooze, {5, :microseconds}}
    end

    defmodule NegativeSnoozeHandler do
      @moduledoc false
      use ObanEvents.Handler

      @impl true
      def handle_event(_event, %Event{}), do: {:snooze, -1}
    end

    # Handlers that crash instead of returning an error
    defmodule RaisingHandler do
      @moduledoc false
      use ObanEvents.Handler

      @impl true
      def handle_event(_event, %Event{}), do: raise("handler crashed")
    end

    defmodule ThrowingHandler do
      @moduledoc false
      use ObanEvents.Handler

      @impl true
      def handle_event(_event, %Event{}), do: throw(:handler_threw)
    end

    # Events module with custom exhausted handler
    defmodule EventsWithExhaustedHandler do
      @moduledoc false
      use ObanEvents, oban: {Oban, max_attempts: 1}

      @events %{
        failing_event: [ObanEventsTest.FailingHandler],
        bare_error_event: [ObanEventsTest.BareErrorHandler],
        error_triple_event: [ObanEventsTest.ErrorTripleHandler],
        nil_event: [ObanEventsTest.NilHandler],
        struct_event: [ObanEventsTest.StructHandler],
        list_event: [ObanEventsTest.ListHandler],
        discard_event: [ObanEventsTest.DiscardHandler],
        bare_discard_event: [ObanEventsTest.BareDiscardHandler],
        snoozing_event: [ObanEventsTest.SnoozingHandler],
        zero_snooze_event: [ObanEventsTest.ZeroSnoozeHandler],
        bad_unit_snooze_event: [ObanEventsTest.BadUnitSnoozeHandler],
        negative_snooze_event: [ObanEventsTest.NegativeSnoozeHandler],
        raising_event: [ObanEventsTest.RaisingHandler],
        throwing_event: [ObanEventsTest.ThrowingHandler]
      }

      # Track calls to handle_exhausted
      @impl true
      def handle_exhausted(event_name, handler_module, event, error) do
        send(self(), {:exhausted_called, event_name, handler_module, event, error})
        :ok
      end
    end

    # Events module without custom exhausted handler (uses default)
    defmodule EventsWithDefaultExhausted do
      @moduledoc false
      use ObanEvents, oban: {Oban, max_attempts: 1}

      @events %{
        failing_event: [ObanEventsTest.FailingHandler]
      }
    end

    test "calls custom handle_exhausted/4 when handler fails max_attempts times" do
      # Emit event that will fail
      assert {:ok, [job]} = EventsWithExhaustedHandler.emit(:failing_event, %{"test" => "data"})

      # Job should be discarded after max_attempts with error
      assert job.state == "discarded"

      # Should have received exhausted callback
      assert_received {:exhausted_called, :failing_event, ObanEventsTest.FailingHandler, event,
                       :always_fails}

      assert event.data == %{"test" => "data"}
      assert event.event_id != nil
    end

    test "calls handle_exhausted/4 when a handler keeps returning a bare :error" do
      capture_log(fn ->
        assert {:ok, [job]} =
                 EventsWithExhaustedHandler.emit(:bare_error_event, %{"test" => "data"})

        assert job.state == "discarded"
      end)

      assert_received {:exhausted_called, :bare_error_event, ObanEventsTest.BareErrorHandler,
                       _event, {:unexpected_return, :error}}
    end

    test "calls handle_exhausted/4 when a handler keeps returning a tuple that starts with :error" do
      capture_log(fn ->
        assert {:ok, [job]} =
                 EventsWithExhaustedHandler.emit(:error_triple_event, %{"test" => "data"})

        assert job.state == "discarded"
      end)

      assert_received {:exhausted_called, :error_triple_event, ObanEventsTest.ErrorTripleHandler,
                       _event, {:unexpected_return, {:error, :smtp, :timeout}}}
    end

    for {event, logged} <- [
          nil_event: "nil",
          struct_event: "%Oban.Job{",
          list_event: "[%Oban.Job{"
        ] do
      test "completes a #{event} job, without handle_exhausted/4, as its return isn't error-like" do
        log =
          capture_log(fn ->
            assert {:ok, [job]} =
                     EventsWithExhaustedHandler.emit(unquote(event), %{"test" => "data"})

            assert job.state == "completed"
          end)

        assert log =~ "Event handler returned unexpected value: #{unquote(logged)}"
        assert log =~ "recorded as completed"
        refute_received {:exhausted_called, _, _, _, _}
      end
    end

    for {event, logged} <- [
          discard_event: "{:discard, :not_wanted}",
          bare_discard_event: ":discard"
        ] do
      test "cancels a #{event} job, without handle_exhausted/4, as Oban's :discard is a cancel" do
        log =
          capture_log(fn ->
            assert {:ok, [job]} =
                     EventsWithExhaustedHandler.emit(unquote(event), %{"test" => "data"})

            assert job.state == "cancelled"
          end)

        assert log =~ "Event handler returned #{unquote(logged)}"
        refute log =~ "recorded as completed"
        refute log =~ "exhausted all retry attempts"
        refute_received {:exhausted_called, _, _, _, _}
      end
    end

    # Before Oban 2.24.0, inline testing mode raises on a period tuple
    @tag :needs_oban_2_24
    test "doesn't call handle_exhausted/4 when a handler snoozes for a valid period" do
      assert {:ok, [job]} = EventsWithExhaustedHandler.emit(:snoozing_event, %{"test" => "data"})

      assert job.state == "scheduled"
      refute_received {:exhausted_called, _, _, _, _}
    end

    test "passes a snooze for 0 seconds through to Oban instead of failing it" do
      log =
        capture_log(fn ->
          assert {:ok, [job]} =
                   EventsWithExhaustedHandler.emit(:zero_snooze_event, %{"test" => "data"})

          assert job.state == "scheduled"
        end)

      refute log =~ "Event handler returned unexpected value"
      refute_received {:exhausted_called, _, _, _, _}
    end

    # Oban would record these jobs as completed, without retrying them
    @tag :needs_oban_2_21
    test "calls handle_exhausted/4 when a handler snoozes with a unit Oban doesn't have" do
      capture_log(fn ->
        assert {:ok, [job]} =
                 EventsWithExhaustedHandler.emit(:bad_unit_snooze_event, %{"test" => "data"})

        assert job.state == "discarded"
      end)

      assert_received {:exhausted_called, :bad_unit_snooze_event,
                       ObanEventsTest.BadUnitSnoozeHandler, _event,
                       {:unexpected_return, {:snooze, {5, :microseconds}}}}
    end

    @tag :needs_oban_2_21
    test "calls handle_exhausted/4 when a handler snoozes for a negative period" do
      capture_log(fn ->
        assert {:ok, [job]} =
                 EventsWithExhaustedHandler.emit(:negative_snooze_event, %{"test" => "data"})

        assert job.state == "discarded"
      end)

      assert_received {:exhausted_called, :negative_snooze_event,
                       ObanEventsTest.NegativeSnoozeHandler, _event,
                       {:unexpected_return, {:snooze, -1}}}
    end

    test "calls handle_exhausted/4 with the exception when a handler raises on its last attempt" do
      # Inline testing mode runs jobs with safe: false, so the crash reaches
      # the caller here, after handle_exhausted/4 has run. A real queue records
      # it on the job and discards the job instead
      capture_log(fn ->
        assert_raise RuntimeError, "handler crashed", fn ->
          EventsWithExhaustedHandler.emit(:raising_event, %{"test" => "data"})
        end
      end)

      assert_received {:exhausted_called, :raising_event, ObanEventsTest.RaisingHandler, _event,
                       %RuntimeError{message: "handler crashed"}}
    end

    test "calls handle_exhausted/4 with an Oban.CrashError when a handler throws on its last attempt" do
      capture_log(fn ->
        # Inline mode re-raises the throw as an Oban.CrashError
        assert_raise Oban.CrashError, fn ->
          EventsWithExhaustedHandler.emit(:throwing_event, %{"test" => "data"})
        end
      end)

      assert_received {:exhausted_called, :throwing_event, ObanEventsTest.ThrowingHandler, _event,
                       %Oban.CrashError{reason: :handler_threw}}
    end

    test "calls handle_exhausted/4 when a job names a handler and event that no longer exist" do
      # A job queued before a deploy that renamed its handler and event. The
      # names are unique so that their atoms don't exist before the job runs
      suffix = System.unique_integer([:positive])
      handler = "Elixir.ObanEventsTest.RenamedHandler#{suffix}"
      event = "renamed_event_#{suffix}"

      job = %Oban.Job{
        args: %{
          "event_name" => event,
          "handler_module" => handler,
          "events_module" => "Elixir.ObanEventsTest.EventsWithExhaustedHandler",
          "data" => %{"test" => "data"},
          "event_id" => UUIDv7.generate(),
          "idempotency_key" => UUIDv7.generate()
        },
        attempt: 3,
        max_attempts: 3
      }

      capture_log(fn ->
        assert_raise UndefinedFunctionError, fn -> DispatchWorker.perform(job) end
      end)

      assert_received {:exhausted_called, event_name, handler_module, _event,
                       %UndefinedFunctionError{}}

      assert Atom.to_string(event_name) == event
      assert Atom.to_string(handler_module) == handler
    end

    test "overriding handle_exhausted/4 compiles without warnings, with or without @impl" do
      for {name, impl} <- [{ImplTrueExhausted, "@impl true"}, {NoImplExhausted, ""}] do
        warnings =
          ExUnit.CaptureIO.capture_io(:stderr, fn ->
            Code.compile_string("""
            defmodule #{inspect(name)} do
              use ObanEvents
              @events %{test_event: [ObanEventsTest.TestHandler]}

              #{impl}
              def handle_exhausted(_event_name, _handler_module, _event, _error), do: :ok
            end
            """)
          end)

        assert warnings == ""
      end
    end

    test "uses default handler when handle_exhausted/4 is not overridden" do
      # Capture logs to verify warning is logged
      log =
        capture_log(fn ->
          assert {:ok, [job]} =
                   EventsWithDefaultExhausted.emit(:failing_event, %{"test" => "data"})

          assert job.state == "discarded"
        end)

      # Should log warning with event details
      assert log =~ "Event handler exhausted all retry attempts"
      assert log =~ "Event: :failing_event"
      assert log =~ "Handler: ObanEventsTest.FailingHandler"
      assert log =~ "Error: :always_fails"

      # Default handler doesn't send messages, just logs
      refute_received {:exhausted_called, _, _, _, _}
    end

    test "stores events_module in job args" do
      assert {:ok, [job]} = EventsWithExhaustedHandler.emit(:failing_event, %{"test" => "data"})

      assert job.args["events_module"] ==
               "Elixir.ObanEventsTest.EventsWithExhaustedHandler"
    end

    test "handles crashing custom handle_exhausted/4 gracefully" do
      # Events module with crashing exhausted handler
      defmodule EventsWithCrashingExhausted do
        @moduledoc false
        use ObanEvents, oban: {Oban, max_attempts: 1}

        @events %{
          failing_event: [ObanEventsTest.FailingHandler]
        }

        # This will crash
        def handle_exhausted(_event_name, _handler_module, _event, _error) do
          raise "Crash in handle_exhausted"
        end
      end

      # Should log error but not crash the worker
      log =
        capture_log(fn ->
          assert {:ok, [job]} =
                   EventsWithCrashingExhausted.emit(:failing_event, %{"test" => "data"})

          assert job.state == "discarded"
        end)

      # Should log warning from worker
      assert log =~ "Event handler exhausted all retry attempts"
      # Should log error about failed callback
      assert log =~ "Failed to call custom handle_exhausted/4"
    end

    test "handles handle_exhausted/4 that throws or exits" do
      defmodule EventsWithThrowingExhausted do
        @moduledoc false
        use ObanEvents, oban: {Oban, max_attempts: 1}

        @events %{failing_event: [ObanEventsTest.FailingHandler]}

        def handle_exhausted(_event_name, _handler_module, _event, _error),
          do: throw(:exhausted_threw)
      end

      defmodule EventsWithExitingExhausted do
        @moduledoc false
        use ObanEvents, oban: {Oban, max_attempts: 1}

        @events %{failing_event: [ObanEventsTest.FailingHandler]}

        def handle_exhausted(_event_name, _handler_module, _event, _error),
          do: exit(:exhausted_exited)
      end

      for {events_module, logged} <- [
            {EventsWithThrowingExhausted, "(throw) :exhausted_threw"},
            {EventsWithExitingExhausted, "(exit) :exhausted_exited"}
          ] do
        log =
          capture_log(fn ->
            assert {:ok, [job]} = events_module.emit(:failing_event, %{"test" => "data"})
            assert job.state == "discarded"
          end)

        assert log =~ "Failed to call custom handle_exhausted/4"
        assert log =~ logged
      end
    end
  end
end
