defmodule ExGIP.BundleTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  alias ExGIP.Bundle
  alias Mix.Tasks.Gip.{Check, Export}

  defmodule Service do
    use ExGIP.Service, id: "https://beta.example", endpoint: "https://beta.example/api/gip"

    capability "capacity.search" do
      input(%{type: "object"})
      interaction(:query)

      governance do
        purpose("search")
        relation("partner")
      end
    end
  end

  defmodule CustomEndpoint do
    use ExGIP.Service,
      id: "https://partner.example",
      endpoint: "https://partner.example/openapi.json"

    capability("capacity.search",
      input: %{type: "object"},
      purpose: "search",
      relation: "partner"
    )
  end

  defmodule CustomBinding do
    use ExGIP.Service,
      id: "https://beta.example",
      endpoint: "grpcs://beta.example:8443",
      binding: "gip.grpc.v1"

    capability("capacity.search",
      input: %{type: "object"},
      purpose: "search",
      relation: "partner"
    )
  end

  defmodule Caller do
    use ExGIP.Service, id: "https://alpha.example"
  end

  defmodule Sentinel do
    def json_schema do
      send(self(), :resolved_module)
      %{"type" => "object"}
    end
  end

  @tag :tmp_dir
  test "writes stable contracts and OpenAPI and loads a pinned bundle", %{tmp_dir: directory} do
    assert {:ok, paths} = Bundle.export(Service, directory)

    assert paths == [
             "schemas/capacity.search/1.0/input.schema.json",
             "schemas/capacity.search/1.0/output.schema.json",
             "openapi.json",
             "manifest.json"
           ]

    assert :ok = Bundle.check(Service, directory)
    assert {:ok, %{manifest: manifest, schemas: schemas}} = Bundle.load(directory)
    assert manifest == Service.manifest()
    assert schemas == Service.schemas()

    openapi = directory |> Path.join("openapi.json") |> File.read!() |> JSON.decode!()
    assert openapi["servers"] == [%{"url" => "https://beta.example/api"}]
    assert openapi["openapi"] == "3.1.1"
    assert [%{"id" => "capacity.search@1.0"}] = openapi["x-gip-capabilities"]

    File.write!(Path.join(directory, "unrelated.json"), ~s({"ours":true}))
    before = File.read!(Path.join(directory, "manifest.json"))
    assert {:ok, ^paths} = Bundle.export(Service, directory)
    assert File.read!(Path.join(directory, "manifest.json")) == before
    assert File.read!(Path.join(directory, "unrelated.json")) == ~s({"ours":true})
  end

  @tag :tmp_dir
  test "exported OpenAPI plans the exact custom HTTP endpoint", %{tmp_dir: directory} do
    assert {:ok, _} = Bundle.export(CustomEndpoint, directory)
    openapi = directory |> Path.join("openapi.json") |> File.read!() |> JSON.decode!()
    assert openapi["servers"] == [%{"url" => "https://partner.example"}]
    assert %{"get" => _, "post" => _} = openapi["paths"]["/openapi.json"]
    refute Map.has_key?(openapi["paths"], "/gip")
    refute Map.has_key?(openapi, "x-gip-websocket")
  end

  @tag :tmp_dir
  test "a custom binding can export and import without an HTTP artifact", %{tmp_dir: directory} do
    assert {:ok, paths} = Bundle.export(CustomBinding, directory)

    assert paths == [
             "schemas/capacity.search/1.0/input.schema.json",
             "schemas/capacity.search/1.0/output.schema.json",
             "manifest.json"
           ]

    refute File.exists?(Path.join(directory, "openapi.json"))
    assert :ok = Bundle.check(CustomBinding, directory)

    assert {:ok,
            %{
              manifest: %{
                "endpoint" => %{"binding" => "gip.grpc.v1", "url" => "grpcs://beta.example:8443"}
              },
              schemas: [_, _]
            }} =
             Bundle.load(directory)
  end

  @tag :tmp_dir
  test "check catches drift and missing files and the export task repairs them", %{
    tmp_dir: directory
  } do
    args = [inspect(Service), "--output", directory]
    assert capture_io(fn -> Export.run(args) end) =~ "manifest.json"
    assert capture_io(fn -> Check.run(args) end) =~ "contracts match"

    path = Path.join(directory, "manifest.json")
    File.write!(path, "{}")
    File.rm!(Path.join(directory, "openapi.json"))

    assert_raise Mix.Error, ~r/missing or changed contracts.*openapi.json, manifest.json/, fn ->
      Check.run(args)
    end

    assert File.read!(path) == "{}"
    assert capture_io(fn -> Export.run(args) end) =~ "manifest.json"
    assert :ok = Bundle.check(Service, directory)
  end

  @tag :tmp_dir
  test "fails on mismatched schema IDs, malformed JSON and missing manifest", %{
    tmp_dir: directory
  } do
    assert {:error, {:file, _, :enoent}} = Bundle.load(directory)
    assert {:ok, [input | _]} = Bundle.export(Service, directory)
    schema = Path.join(directory, input)
    File.write!(schema, ~s({"$id":"https://external.example/input.json"}))
    assert {:error, {:schema_id, ^schema, _}} = Bundle.load(directory)
    File.write!(schema, ~s({"$id":1,"$id":2}))
    assert {:error, {:file, ^schema, :duplicate_key}} = Bundle.load(directory)

    manifest = Path.join(directory, "manifest.json")
    File.write!(manifest, "{}")
    assert {:error, {:contract, "invalid manifest"}} = Bundle.load(directory)
  end

  @tag :tmp_dir
  test "loading portable schemas never calls a local JSV module resolver", %{tmp_dir: directory} do
    assert {:ok, [input | _]} = Bundle.export(Service, directory)
    path = Path.join(directory, input)
    schema = path |> File.read!() |> JSON.decode!()

    for field <- ["$ref", "$dynamicRef", "$id", "$schema"] do
      document =
        Map.put(schema, "$defs", %{
          "unsafe" => %{field => "jsv:module:" <> Atom.to_string(Sentinel)}
        })

      File.write!(path, JSON.encode!(document))

      assert {:error, {:contract, "JSV internal URIs are unavailable in GIP schemas"}} =
               Bundle.load(directory)

      refute_received :resolved_module
    end
  end

  @tag :tmp_dir
  test "path traversal through capability IDs is rejected as an invalid manifest",
       %{tmp_dir: directory} do
    assert {:ok, _} = Bundle.export(Service, directory)

    manifest =
      Map.update!(Service.manifest(), "capabilities", fn [cap] ->
        [Map.put(cap, "id", "../../../outside")]
      end)

    File.write!(Path.join(directory, "manifest.json"), JSON.encode!(manifest))
    assert {:error, {:contract, "invalid manifest"}} = Bundle.load(directory)
  end

  @tag :tmp_dir
  test "caller-only services and unrelated modules have no export", %{tmp_dir: directory} do
    assert {:error, :no_manifest} = Bundle.export(Caller, directory)
    assert {:error, :invalid_service} = Bundle.export(String, directory)
    assert_raise Mix.Error, ~r/provide one service module/, fn -> Export.run([]) end

    assert_raise Mix.Error, ~r/could not export/, fn ->
      Export.run([inspect(Caller), "--output", directory])
    end

    assert_raise Mix.Error, ~r/could not check/, fn ->
      Check.run([inspect(Caller), "--output", directory])
    end
  end

  @tag :tmp_dir
  test "refuses descendant directory symlinks for writes and imports", %{tmp_dir: directory} do
    bundle = Path.join(directory, "bundle")
    outside = Path.join(directory, "outside")
    link = Path.join(bundle, "schemas")
    File.mkdir!(bundle)
    File.mkdir!(outside)
    File.ln_s!(outside, link)

    assert {:error, {:file, ^link, :unsafe_path}} = Bundle.export(Service, bundle)
    assert File.ls!(outside) == []
    refute File.exists?(Path.join(bundle, "manifest.json"))

    File.rm!(link)
    assert {:ok, _} = Bundle.export(Service, bundle)
    File.rename!(link, Path.join(outside, "schemas"))
    File.ln_s!(Path.join(outside, "schemas"), link)

    assert {:error, {:file, ^link, :unsafe_path}} = Bundle.load(bundle)
    assert {:error, {:drift, [_, _]}} = Bundle.check(Service, bundle)
  end

  @tag :tmp_dir
  test "checks and imports reject files linked outside the bundle", %{tmp_dir: directory} do
    bundle = Path.join(directory, "bundle")
    assert {:ok, [relative | _]} = Bundle.export(Service, bundle)
    schema = Path.join(bundle, relative)
    outside = Path.join(directory, "outside.schema.json")
    File.rename!(schema, outside)
    File.ln_s!(outside, schema)

    assert {:error, {:file, ^schema, :unsafe_path}} = Bundle.load(bundle)
    assert {:error, {:file, ^schema, :unsafe_path}} = Bundle.export(Service, bundle)
    assert {:error, {:drift, [^relative]}} = Bundle.check(Service, bundle)
  end

  @tag :tmp_dir
  test "export returns a filesystem error when output is an existing regular file", %{
    tmp_dir: directory
  } do
    target = Path.join(directory, "file")
    File.write!(target, "keep")
    assert {:error, {:file, _, _}} = Bundle.export(Service, target)
    assert File.read!(target) == "keep"
  end
end
