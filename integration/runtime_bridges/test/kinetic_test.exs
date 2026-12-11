defmodule RuntimeBridges.KineticTest do
  use ExUnit.Case, async: true

  import Plug.Conn
  import Plug.Test

  alias ExGIP.Service.Registry
  alias ExGIP.ServicePlug
  alias ExGIPKinetic.Registry, as: KineticRegistry
  alias RuntimeBridges.Fixture

  @reference "animals.report@1.0"
  @admin :animalia_operator
  @command ~s(REPORT ANIMAL WITH: LOCATION="Como")
  @input %{"location" => "Como"}
  @kinetic "/mcp/kinetic"
  @standard "/mcp"

  setup context do
    options =
      if context[:validate_kinetic],
        do: [registry_options: [validate: &validate_kinetic/1]],
        else: []

    environment = Fixture.start!(context, options)
    %{environment: environment, mount: ServicePlug.init(Fixture.service_options(environment))}
  end

  test "Kinetic discovery follows publication, metadata edits and interface changes", %{
    environment: environment,
    mount: mount
  } do
    assert %{"tools" => descriptors} = mcp(mount, @kinetic, 1, "tools/list", %{})

    assert Enum.map(descriptors, & &1["name"]) ==
             ~w(action.command action.dictionary action.discover action.language)

    assert %{"name" => "Action Language"} = kinetic(mount, 1, "action.language")
    assert %{"commands" => [], "available_actions" => 0} = dictionary(mount, 1)
    assert %{"actions" => []} = discover(mount, 1)

    assert %{number: 2} =
             Fixture.publish!(environment, fn registry, draft, admin ->
               :ok = Registry.add_capability(registry, draft, Fixture.capability(), admin)
               assert %{"commands" => []} = dictionary(mount, 1)
               :ok
             end)

    assert %{"commands" => ["REPORT ANIMAL"], "slots" => ["LOCATION"], "available_actions" => 1} =
             dictionary(mount, 2)

    assert %{
             "ranking" => "lexical",
             "actions" => [
               %{
                 "target" => %{"id" => "animals.report", "version" => "1.0"},
                 "slots" => [%{"name" => "LOCATION", "required" => true, "type" => "string"}]
               }
             ]
           } = discover(mount, 2)

    assert %{number: 3} =
             Fixture.publish!(environment, fn registry, draft, admin ->
               Registry.update_capability(
                 registry,
                 draft,
                 @reference,
                 [language: %{canonical: "REPORT ANIMAL", aliases: ["REPORT STRAY"]}],
                 admin
               )
             end)

    assert %{"commands" => ["REPORT ANIMAL", "REPORT STRAY"], "available_actions" => 1} =
             dictionary(mount, 3)

    assert %{"actions" => [%{"target" => %{"version" => "1.0"}, "aliases" => ["REPORT STRAY"]}]} =
             discover(mount, 3)

    assert %{"status" => "awaiting_approval"} =
             command(mount, 3, "alias-1", ~s(REPORT STRAY WITH: LOCATION="Como"))

    assert %{number: 4} =
             Fixture.publish!(environment, fn registry, draft, admin ->
               Registry.set_interfaces(registry, draft, without_kinetic(registry), admin)
             end)

    assert request(mount, :post, @kinetic, rpc("tools/list", %{})).status == 404

    assert %{"tools" => [%{"name" => "animals.report.v1.0"}, %{"name" => "gip.request.status"}]} =
             mcp(mount, @standard, 4, "tools/list", %{})
  end

  test "retirement retains the Kinetic outcome while a new version uses its own slots", %{
    environment: environment,
    mount: mount
  } do
    publish_initial!(environment)
    assert %{"status" => "awaiting_approval"} = command(mount, 2, "old-report", @command)

    newer_version =
      Fixture.capability(
        version: "2.0",
        input_schema: %{
          "type" => "object",
          "properties" => %{
            "location" => %{"type" => "string"},
            "priority" => %{"type" => "integer"}
          },
          "required" => ["location", "priority"],
          "additionalProperties" => false
        }
      )

    assert %{number: 3} =
             Fixture.publish!(environment, fn registry, draft, admin ->
               :ok = Registry.retire_capability(registry, draft, @reference, admin)
               Registry.add_capability(registry, draft, newer_version, admin)
             end)

    assert %{"actions" => [%{"target" => %{"version" => "2.0"}, "slots" => slots}]} =
             discover(mount, 3)

    assert Enum.any?(
             slots,
             &match?(%{"name" => "PRIORITY", "type" => "integer", "required" => true}, &1)
           )

    assert %{"status" => "awaiting_approval"} = status(mount, 3, "old-report")

    assert %{"isError" => true} =
             kinetic_result(mount, 3, "action.command", %{
               "cmd" => @command,
               "request_id" => "new-report",
               "target" => %{"id" => "animals.report", "version" => "1.0"}
             })

    assert %{"isError" => true} =
             kinetic_result(mount, 3, "action.command", %{
               "cmd" => @command,
               "request_id" => "new-report"
             })

    Fixture.approve!(environment, "old-report")

    assert %{
             "status" => "completed",
             "output" => %{"reference" => @reference, "report_count" => 1}
           } = retry_over_rest(mount, 3, "old-report")

    assert %{"status" => "completed", "output" => %{"reference" => @reference}} =
             status(mount, 3, "old-report")

    command = ~s(REPORT ANIMAL WITH: LOCATION="Como" PRIORITY=3)
    assert %{"status" => "awaiting_approval"} = command(mount, 3, "new-report", command)
    Fixture.approve!(environment, "new-report")

    assert %{
             "status" => "completed",
             "output" => %{"reference" => "animals.report@2.0", "report_count" => 2}
           } = command(mount, 3, "new-report", command)
  end

  test "revocation withdraws the Kinetic command and blocks a previously approved effect", %{
    environment: environment,
    mount: mount
  } do
    publish_initial!(environment)
    assert %{"status" => "awaiting_approval"} = command(mount, 2, "revoked-report", @command)
    Fixture.approve!(environment, "revoked-report")

    assert %{number: 3} =
             Fixture.publish!(environment, fn registry, draft, admin ->
               Registry.disable_capability(registry, draft, @reference, admin)
             end)

    assert %{"commands" => [], "available_actions" => 0} = dictionary(mount, 3)
    assert %{"actions" => []} = discover(mount, 3)

    assert %{"isError" => true} =
             kinetic_result(mount, 3, "action.command", %{
               "cmd" => @command,
               "request_id" => "revoked-new-report"
             })

    assert %{"status" => "declined", "reason" => "capability_revoked"} =
             retry_over_rest(mount, 3, "revoked-report")

    assert %{"status" => "declined", "reason" => "capability_revoked"} =
             status(mount, 3, "revoked-report")

    assert %{number: 4} =
             Fixture.publish!(environment, fn registry, draft, admin ->
               Registry.enable_capability(registry, draft, @reference, admin)
             end)

    assert %{"status" => "awaiting_approval"} = command(mount, 4, "allowed-report", @command)
    Fixture.approve!(environment, "allowed-report")

    assert %{"status" => "completed", "output" => %{"report_count" => 1}} =
             command(mount, 4, "allowed-report", @command)
  end

  @tag validate_kinetic: true
  test "an application validator rejects invalid Action Language before replacing the catalog", %{
    environment: environment,
    mount: mount
  } do
    publish_initial!(environment)
    registry = environment.registry
    assert {:ok, draft, 2} = Registry.open_draft(registry, @admin)

    assert :ok =
             Registry.update_capability(
               registry,
               draft,
               @reference,
               [language: %{canonical: "REPORT ANIMAL!"}],
               @admin
             )

    assert {:error, {"animals.report", "1.0", :invalid_command_head}} =
             Registry.publish(registry, draft, @admin, expected_revision: 2)

    assert %{number: 2} = Registry.snapshot(registry)
    assert %{"commands" => ["REPORT ANIMAL"]} = dictionary(mount, 2)
    assert %{"actions" => [%{"canonical" => "REPORT ANIMAL"}]} = discover(mount, 2)

    assert :ok = Registry.set_interfaces(registry, draft, without_kinetic(registry), @admin)
    assert {:ok, %{number: 3}} = Registry.publish(registry, draft, @admin, expected_revision: 2)

    assert %{"tools" => [%{"name" => "animals.report.v1.0"} | _]} =
             mcp(mount, @standard, 3, "tools/list", %{})
  end

  defp validate_kinetic(revision) do
    kinetic? =
      revision.bundle.interfaces
      |> Keyword.get_values(:mcp)
      |> Enum.any?(&(&1[:mode] == :kinetic))

    if kinetic? do
      with {:ok, _entries} <- KineticRegistry.import_capabilities(revision.bundle.catalog),
           do: :ok
    else
      :ok
    end
  end

  defp without_kinetic(registry) do
    interfaces = Registry.snapshot(registry).definition.interfaces
    Enum.reject(interfaces, &match?(%{"mode" => "kinetic"}, &1))
  end

  defp publish_initial!(environment) do
    assert %{number: 2} =
             Fixture.publish!(environment, fn registry, draft, admin ->
               Registry.add_capability(registry, draft, Fixture.capability(), admin)
             end)
  end

  defp dictionary(mount, revision), do: kinetic(mount, revision, "action.dictionary")

  defp discover(mount, revision),
    do: kinetic(mount, revision, "action.discover", %{"query" => "report animal"})

  defp command(mount, revision, request_id, command),
    do:
      kinetic(mount, revision, "action.command", %{"cmd" => command, "request_id" => request_id})

  defp status(mount, revision, request_id),
    do:
      kinetic(mount, revision, "action.command", %{
        "operation" => "status",
        "request_id" => request_id
      })

  defp retry_over_rest(mount, revision, request_id) do
    mount
    |> request(:post, "/api/capabilities/animals.report/1.0", %{
      "request_id" => request_id,
      "input" => @input
    })
    |> response(200, revision)
  end

  defp kinetic(mount, revision, tool, arguments \\ %{}) do
    assert %{"structuredContent" => output} = kinetic_result(mount, revision, tool, arguments)
    output
  end

  defp kinetic_result(mount, revision, tool, arguments) do
    mcp(mount, @kinetic, revision, "tools/call", %{"name" => tool, "arguments" => arguments})
  end

  defp mcp(mount, path, revision, method, params) do
    assert %{"result" => result} =
             request(mount, :post, path, rpc(method, params)) |> response(200, revision)

    result
  end

  defp rpc(method, params),
    do: %{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params}

  defp request(mount, method, path, body) do
    method
    |> conn(path, JSON.encode!(body))
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", "Bearer alice-test")
    |> ServicePlug.call(mount)
  end

  defp response(conn, status, revision) do
    assert conn.status == status
    assert get_resp_header(conn, "x-gip-service-revision") == [Integer.to_string(revision)]
    JSON.decode!(conn.resp_body)
  end
end
