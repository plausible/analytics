defmodule Plausible.OperationTest do
  use ExUnit.Case, async: true

  alias Plausible.Auth.{ApiKey, CredentialContext, User}
  alias Plausible.Operation.InputSchemaError

  defmodule EchoOperation do
    use Plausible.Operation,
      name: "echo",
      title: "Echo",
      description: "Returns its input and options.",
      input_schema_path: "priv/json-schemas/query-api-schema.json"

    @impl true
    def authorize(%CredentialContext{scopes: scopes}) do
      if "echo" in scopes, do: :ok, else: {:error, :insufficient_scope}
    end

    @impl true
    def execute(_credential_context, input, opts), do: {:ok, {input, opts}}
  end

  @valid_input %{"site_id" => "example.com", "metrics" => ["visitors"], "date_range" => "all"}

  test "executes with the input and the options" do
    assert {:ok, {@valid_input, [now: :now]}} =
             EchoOperation.run(context(["echo"]), @valid_input, now: :now)
  end

  test "refuses on failed authorize before it validates the input" do
    assert {:error, :insufficient_scope} = EchoOperation.run(context([]), %{})
  end

  test "refuses input that does not match the input schema" do
    assert {:error, %InputSchemaError{code: :failed_schema_validation, message: message}} =
             EchoOperation.run(context(["echo"]), Map.delete(@valid_input, "metrics"))

    assert message =~ "metrics"
  end

  defp context(scopes) do
    CredentialContext.new(%ApiKey{}, %User{}, scopes, nil)
  end
end
