defmodule Phantom.DashboardTest.PayerSchema do
  use Phantom.Tool.JSONSchema

  input_schema do
    field(:name, :string)
    field(:iban, :string, redact: true)
  end
end
