defmodule ExGIP.Spectre.IntegrationTest do
  use ExUnit.Case, async: true

  alias ExGIP.{Client, Example, Request, Transport}
  alias ExGIP.Spectre.Demo.Session
  alias ExGIP.Spectre.Tool
  alias Spectre.Server

  @alpha "https://alpha.example"
  @beta "https://beta.example"
  @edge "alpha-beta"
  @subject "operator-1"
  @other_subject "operator-2"
  @expiry ~U[2030-06-01 12:00:00Z]
  @moduletag tmp_dir: System.pid()

  setup %{tmp_dir: directory} do
    keys = Example.keys()

    beta = gateway(Example.options(@beta, keys, directory, store: :ets))
    :ok = ExGIP.put_relation(beta, Example.doc(@edge, "relation"))

    alpha = gateway(Example.options(@alpha, keys, directory, store: :ets))
    client = Client.new(alpha, {Transport.Local, beta})
    runtime = runtime(%{@subject => client, @other_subject => client})
    server = server(runtime, @subject)

    %{alpha: alpha, beta: beta, keys: keys, runtime: runtime, server: server}
  end

  test "requires actual GAM consent before sending, then observes the receiver's independent decision",
       c do
    ref = "alpha-consent"
    request = approve_receiver(c.beta, ref, "sample-unit")
    {:ok, interaction} = Server.input(c.server, "submit #{ref} sample-unit")

    Session.decide(c.server, interaction, :confirm, fn material ->
      assert is_binary(material["presentation_ref"])
      assert material["rendered_payload"] =~ @beta
      assert material["rendered_payload"] =~ "capacity_planning"
      assert {:error, :unknown_request} = ExGIP.status(c.beta, :inbound, @alpha, request.id)
    end)

    assert Session.reply(c.server) == "Submitted"
    assert {:ok, %{"status" => "received"}} = ExGIP.status(c.beta, :inbound, @alpha, request.id)

    assert %{"sequence" => 1, "status" => "received"} = observe(c.server, ref)
    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(c.beta, @alpha, request.id)
    assert {:ok, %{"status" => "completed"}} = ExGIP.advance(c.beta, @alpha, request.id)

    assert %{
             "sequence" => 3,
             "status" => "completed",
             "output" => %{"allocation_ref" => "ref-sample-unit"}
           } = observe(c.server, ref)
  end

  test "rejecting the presentation leaves both GIP gateways without a request", c do
    ref = "rejected"
    request = prepare(@subject, ref, "sample-unit")
    {:ok, interaction} = Server.input(c.server, "submit #{ref} sample-unit")
    :ok = Session.decide(c.server, interaction, :reject)
    assert Session.reply(c.server) == "Consent refused"
    assert {:error, :unknown_request} = ExGIP.status(c.beta, :inbound, @alpha, request.id)
    assert {:error, :unknown_request} = ExGIP.status(c.alpha, :outbound, @beta, request.id)
  end

  test "a second subject cannot observe another subject's interaction by reference", c do
    ref = "shared-label"
    request = approve_receiver(c.beta, ref, "sample-unit")
    submit(c.server, ref, "sample-unit")

    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(c.beta, @alpha, request.id)
    assert {:ok, %{"status" => "completed"}} = ExGIP.advance(c.beta, @alpha, request.id)

    other_server = server(c.runtime, @other_subject)
    assert observe(other_server, ref) == "Observation unavailable"
    assert %{"status" => "completed"} = observe(c.server, ref)
    refute request.id == Tool.handle(Session.config(), @other_subject, ref).id
  end

  test "approved GIP submission cannot waive policy at Beta", c do
    ref = "revoked"
    request = approve_receiver(c.beta, ref, "sample-unit")
    submit(c.server, ref, "sample-unit")
    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(c.beta, @alpha, request.id)

    :ok =
      ExGIP.put_relation(c.beta, Map.put(Example.doc(@edge, "relation"), "state", "closed"))

    assert {:ok, %{"status" => "declined", "reason" => "inactive_relation"}} =
             ExGIP.advance(c.beta, @alpha, request.id)

    assert %{"status" => "declined", "reason" => "inactive_relation"} = observe(c.server, ref)
  end

  test "a supervised observation Activity reads the same verified journal", c do
    ref = "supervised"
    request = approve_receiver(c.beta, ref, "sample-unit")
    submit(c.server, ref, "sample-unit")

    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(c.beta, @alpha, request.id)
    assert {:ok, %{"status" => "completed"}} = ExGIP.advance(c.beta, @alpha, request.id)

    server = c.server
    {:ok, _} = Server.input(server, "activity #{ref}")
    assert_receive {Server, ^server, {:activity, %{ref: activity_ref}, :started}}, 5_000

    assert_receive {Server, ^server,
                    {:activity, %{ref: ^activity_ref},
                     {:completed, %{"status" => "completed", "sequence" => 3}}}},
                   5_000
  end

  test "GAM confirmation cannot override Alpha's current disclosure policy", %{
    beta: beta,
    tmp_dir: dir,
    keys: keys
  } do
    denied_dir = Path.join(dir, "denied")
    File.mkdir!(denied_dir)

    alpha =
      gateway(
        Example.options(@alpha, keys, denied_dir, store: :ets, context: %{peers: []}),
        :denied
      )

    client = Client.new(alpha, {Transport.Local, beta})
    own_runtime = runtime(%{@subject => client}, :denied_runtime)
    denied_server = server(own_runtime, @subject, :denied_server)
    ref = "disclosure-denied"
    request = prepare(@subject, ref, "sample-unit")
    {:ok, interaction} = Server.input(denied_server, "submit #{ref} sample-unit")
    :ok = Session.decide(denied_server, interaction, :confirm)
    assert Session.reply(denied_server) == "Submission refused"
    assert {:error, :unknown_request} = ExGIP.status(beta, :inbound, @alpha, request.id)
  end

  test "submits over HTTP and receives verified observations over WebSocket in a new conversation",
       c do
    listener = start_supervised!({ExGIP.HTTP, gateway: c.beta})
    {:ok, {_host, port}} = ExGIP.HTTP.address(listener)
    base = "127.0.0.1:#{port}"
    http = Client.new(c.alpha, {Transport.HTTP, url: "http://#{base}/gip"})
    socket = Client.new(c.alpha, {Transport.WebSocket, url: "ws://#{base}/gip/ws"})

    http_runtime = runtime(%{@subject => http}, :http_runtime)
    websocket_runtime = runtime(%{@subject => socket}, :socket_runtime)
    sending_server = server(http_runtime, @subject, :http_conversation)
    observing_server = server(websocket_runtime, @subject, :socket_conversation)

    ref = "multi-carrier"
    request = approve_receiver(c.beta, ref, "sample-unit")
    submit(sending_server, ref, "sample-unit")
    assert {:ok, %{"status" => "received"}} = ExGIP.status(c.beta, :inbound, @alpha, request.id)
    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(c.beta, @alpha, request.id)
    assert {:ok, %{"status" => "completed"}} = ExGIP.advance(c.beta, @alpha, request.id)
    assert %{"status" => "completed", "sequence" => 3} = observe(observing_server, ref)
  end

  test "a repeated approved proposal resolves to the same GIP request and effect", c do
    ref = "stable-reference"
    request = approve_receiver(c.beta, ref, "sample-unit")
    submit(c.server, ref, "sample-unit")
    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(c.beta, @alpha, request.id)
    assert {:ok, %{"status" => "completed"} = outcome} = ExGIP.advance(c.beta, @alpha, request.id)
    submit(c.server, ref, "sample-unit")
    assert {:ok, ^outcome} = ExGIP.advance(c.beta, @alpha, request.id)
    assert %{"status" => "completed", "sequence" => 3} = observe(c.server, ref)
  end

  defmodule LostAcknowledgement do
    @moduledoc false
    @behaviour ExGIP.Transport

    @impl true
    @spec exchange(binary(), GenServer.server()) ::
            {:ok, :accepted | binary()} | {:error, term()}
    def exchange(bytes, gateway) do
      case ExGIP.dispatch(gateway, bytes) do
        {:ok, :accepted} -> {:error, :link_interrupted}
        response -> response
      end
    end
  end

  test "reconciles an accepted proposal after the carrier loses its acknowledgement", c do
    client = Client.new(c.alpha, {LostAcknowledgement, c.beta})
    lossy_runtime = runtime(%{@subject => client}, :lossy_runtime)
    lossy_server = server(lossy_runtime, @subject, :lossy_conversation)

    ref = "lost-ack"
    request = approve_receiver(c.beta, ref, "sample-unit")
    {:ok, interaction} = Server.input(lossy_server, "submit #{ref} sample-unit")
    :ok = Session.decide(lossy_server, interaction, :confirm)

    assert Session.reply(lossy_server) == "Check delivery"
    assert {:ok, %{"status" => "received"}} = ExGIP.status(c.beta, :inbound, @alpha, request.id)
    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(c.beta, @alpha, request.id)
    assert {:ok, %{"status" => "completed"}} = ExGIP.advance(c.beta, @alpha, request.id)
    assert %{"status" => "completed", "sequence" => 3} = observe(lossy_server, ref)
  end

  test "invalid references, extra authority fields and invalid deadlines never become proposals" do
    asserts = [
      %{request_ref: "../../foreign", input: %{}, expires_at: "2030-01-01T12:00:00Z"},
      %{request_ref: "local", input: %{}, expires_at: "2030-01-01T12:00:00Z", to: "other"},
      %{request_ref: "local", input: %{}, expires_at: "no-time"}
    ]

    for payload <- asserts do
      assert {:error, :invalid_request_arguments} =
               Tool.prepare(:submit, payload, %{config: Session.config()})
    end
  end

  defp submit(server, ref, unit) do
    {:ok, interaction} = Server.input(server, "submit #{ref} #{unit}")
    :ok = Session.decide(server, interaction, :confirm)
    assert Session.reply(server) == "Submitted"
  end

  defp observe(server, ref) do
    {:ok, _} = Server.input(server, "observe #{ref}")
    response = Session.reply(server)

    case JSON.decode(response) do
      {:ok, observation} -> observation
      {:error, _} -> response
    end
  end

  defp approve_receiver(beta, ref, unit) do
    request = prepare(@subject, ref, unit)
    :ok = ExGIP.put_review(beta, Request.encode(request), Example.facts(@edge))
    request
  end

  defp prepare(subject, ref, unit) do
    Tool.build_request(
      Session.config(),
      subject,
      %{"request_ref" => ref, "input" => %{"unit_ref" => unit}},
      @expiry
    )
  end

  defp gateway(options, id \\ nil) do
    start_supervised!(Supervisor.child_spec({ExGIP, options}, id: id || options[:owner]))
  end

  defp runtime(clients, id \\ :stack) do
    start_supervised!(%{id: id, start: {Session, :start_runtime, [clients]}, type: :supervisor})
  end

  defp server(runtime, subject, id \\ nil) do
    options = Session.options(runtime, subject)

    options =
      Keyword.update!(options, :identity, &Map.put(&1, :conversation, to_string(id || subject)))

    start_supervised!(Supervisor.child_spec({Server, options}, id: id || subject))
  end
end
