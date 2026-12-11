Code.require_file("domains.exs", __DIR__)

defmodule ExGIP.A2AExample do
  @moduledoc "Runs a signed allocation through a loopback A2A SendMessage endpoint."

  alias ExGIP.{A2A, Client, Example, HTTP, Transport, Wire}
  alias Plug.Conn

  @alpha "https://alpha.example"
  @beta "https://beta.example"
  @edge "alpha-beta"
  @token "Bearer demo-alpha"

  @doc "Starts two gateways and an HTTP endpoint for the negotiated A2A extension."
  @spec run() :: :ok
  def run do
    keys = Example.keys()
    parser = Plug.Parsers.init(parsers: [:json], json_decoder: JSON)

    children = [
      gateway(:a2a_alpha, @alpha, keys),
      gateway(:a2a_beta, @beta, keys),
      Supervisor.child_spec(
        {Bandit, ip: {127, 0, 0, 1}, port: 0, startup_log: false, plug: {&serve/2, parser}},
        id: :a2a_listener
      )
    ]

    {:ok, supervisor} = Supervisor.start_link(children, strategy: :one_for_one)

    try do
      {:a2a_listener, listener, _, _} =
        List.keyfind(Supervisor.which_children(supervisor), :a2a_listener, 0)

      {:ok, {{127, 0, 0, 1}, port}} = HTTP.address(listener)
      exchange("http://127.0.0.1:#{port}/rpc")
    after
      Supervisor.stop(supervisor)
    end
  end

  defp exchange(url) do
    raw = Example.raw(@edge, "request")
    :ok = ExGIP.put_relation(:a2a_beta, Example.doc(@edge, "relation"))
    :ok = ExGIP.put_review(:a2a_beta, raw, Example.facts(@edge))

    client = Client.new(:a2a_alpha, {Transport.A2A, send: &send_rpc(url, @token, &1)})
    {:ok, signed} = ExGIP.send_request(:a2a_alpha, raw)
    denied = A2A.request(Wire.pack(signed), "untrusted")
    {:ok, reply} = send_rpc(url, "Bearer unknown", denied)
    {:error, :unauthenticated_or_misaddressed} = A2A.decode_response(reply, "untrusted")
    IO.puts("1. L'host A2A rifiuta il mittente senza credenziali valide.")

    {:ok, handle} = Client.submit(client, raw)
    {:ok, %{"status" => "received", "sequence" => 1}} = Client.sync(client, handle)
    IO.puts("2. SendMessage consegna #{handle.id}. Beta firma la ricevuta received.")

    {:ok, %{"status" => "admitted"}} = ExGIP.advance(:a2a_beta, @alpha, handle.id)
    {:ok, %{"status" => "completed"}} = ExGIP.advance(:a2a_beta, @alpha, handle.id)
    digest = Wire.digest(raw)

    {:ok, %{"status" => "completed", "sequence" => 3, "request_digest" => ^digest}} =
      Client.sync(client, handle)

    IO.puts(
      "3. Alpha verifica la firma e il legame con la richiesta. Esito completed, sequenza 3."
    )

    {:ok, ^handle} = Client.retry(client, handle)
    {:ok, %{"status" => "completed", "sequence" => 3}} = Client.sync(client, handle)
    IO.puts("4. Il ritentativo conserva lo stesso esito e la stessa sequenza.")
  end

  defp gateway(name, identity, keys) do
    options = Example.options(identity, keys, ".", store: :ets, name: name)
    Supervisor.child_spec({ExGIP, options}, id: name)
  end

  defp send_rpc(url, token, request) do
    headers = [
      {"authorization", token},
      {"a2a-version", "1.0"},
      {"a2a-extensions", A2A.extension()}
    ]

    case Req.post(url, json: request, headers: headers, retry: false) do
      {:ok, %{status: 200, body: body}} -> {:ok, body}
      {:ok, %{status: status}} -> {:error, {:http_status, status}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp serve(%{method: "POST", path_info: ["rpc"]} = conn, parser) do
    with ["1.0"] <- Conn.get_req_header(conn, "a2a-version"),
         [extension] <- Conn.get_req_header(conn, "a2a-extensions"),
         true <- extension == A2A.extension() do
      conn = Plug.Parsers.call(conn, parser)
      credentials = Conn.get_req_header(conn, "authorization")

      reply =
        A2A.dispatch(:a2a_beta, conn.body_params, credentials, authenticate: &authenticate/1)

      conn
      |> Conn.put_resp_content_type("application/json")
      |> Conn.send_resp(200, JSON.encode!(reply))
    else
      _ -> Conn.send_resp(conn, 400, "Select A2A 1.0 and the GIP extension.")
    end
  end

  defp serve(conn, _parser), do: Conn.send_resp(conn, 404, "Not found.")

  defp authenticate([@token]), do: {:ok, @alpha}
  defp authenticate(_credentials), do: {:error, :unauthenticated}
end

ExGIP.A2AExample.run()
