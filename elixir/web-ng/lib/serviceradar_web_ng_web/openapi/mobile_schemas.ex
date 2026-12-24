defmodule ServiceRadarWebNGWeb.OpenAPI.MobileSchemas do
  @moduledoc "Building blocks for the OpenAPI definitions of the mobile apps' endpoints."

  alias OpenApiSpex.MediaType
  alias OpenApiSpex.Parameter
  alias OpenApiSpex.Reference
  alias OpenApiSpex.RequestBody
  alias OpenApiSpex.Response
  alias OpenApiSpex.Schema

  @doc "An object that always has all of `properties`."
  def object(properties) do
    %Schema{type: :object, required: Map.keys(properties), properties: properties}
  end

  def array(items), do: %Schema{type: :array, items: items}
  def string, do: %Schema{type: :string}
  def string(description), do: %Schema{type: :string, description: description}
  def number, do: %Schema{type: :number}
  def boolean, do: %Schema{type: :boolean}
  def uuid, do: %Schema{type: :string, format: :uuid}
  def one_of(values), do: %Schema{type: :string, enum: values}

  def nullable(%Schema{} = schema, description \\ nil),
    do: %{schema | nullable: true, description: description || schema.description}

  def path(description), do: %Schema{type: :string, pattern: "^/", description: description}

  def reference(schema), do: %Reference{"$ref": "#/components/schemas/" <> schema}

  def json_response(description, schema) do
    %Response{description: description, content: %{"application/json" => %MediaType{schema: reference(schema)}}}
  end

  def path_parameter(name, description) do
    %Parameter{name: name, in: :path, required: true, schema: string(), description: description}
  end

  def body(schema) do
    %RequestBody{required: true, content: %{"application/json" => %MediaType{schema: reference(schema)}}}
  end

  @doc "The answers every signed-in endpoint can give besides its own."
  def signed_in_errors do
    %{
      401 => json_response("Unauthenticated", "MobileError"),
      403 => json_response("The token's scope does not allow this route", "MobileError"),
      429 => json_response("Too many requests", "MobileError")
    }
  end
end
