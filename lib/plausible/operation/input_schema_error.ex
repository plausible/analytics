defmodule Plausible.Operation.InputSchemaError do
  @moduledoc """
  The input of a `Plausible.Operation` does not match its input schema.
  """

  defstruct [:message, code: :failed_schema_validation]

  @type t() :: %__MODULE__{code: :failed_schema_validation, message: String.t()}
end
