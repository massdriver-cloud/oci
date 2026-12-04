defmodule OCI.Plug.Handler do
  @moduledoc """
  Handles OCI requests.

  This module is responsible for dispatching OCI requests to the appropriate
  handler function.

  It also validates the repository name and handles pagination.
  """
  import Plug.Conn
  alias OCI.Registry
  alias OCI.Pagination

  def handle(%{halted: true} = conn), do: conn

  def handle(%{assigns: %{oci_ctx: ctx}} = conn) when ctx.endpoint == :ping do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, "{}")
  end

  def handle(%{assigns: %{oci_ctx: ctx}} = conn) do
    case Registry.validate_repository_name(conn.private[:oci_registry], ctx.repo) do
      {:ok, repo} ->
        registry = conn.private[:oci_registry]

        # Expects a conn as a success or a failure, alternatively return an error
        # to be handled by the default error handler.
        case dispatch(conn, ctx.endpoint, registry, repo, ctx.resource, ctx) do
          %Plug.Conn{} = conn ->
            conn

          {:error, oci_error_status, details} ->
            error_resp(conn, oci_error_status, details)
        end

      {:error, oci_error_status, details} ->
        error_resp(conn, oci_error_status, details)
    end
  end

  @spec dispatch(
          conn :: Plug.Conn.t(),
          endpoint :: atom(),
          registry :: Registry.t(),
          repo :: String.t(),
          id :: String.t(),
          ctx :: OCI.Context.t()
        ) :: Plug.Conn.t() | {:error, atom(), map() | String.t()}
  defp dispatch(%{method: "GET"} = conn, :tags_list, registry, repo, _id, ctx) do
    pag = pagination(conn.query_params)

    with {:ok, tags} <- Registry.list_tags(registry, repo, pag, ctx) do
      conn =
        if pag.n != nil and length(tags) == pag.n do
          last = List.last(tags)

          link =
            "</#{Registry.api_version()}/#{repo}/tags/list?n=#{pag.n}&last=#{last}>; rel=\"next\""

          put_resp_header(conn, "link", link)
        else
          conn
        end

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(%{name: repo, tags: tags}))
    end
  end

  # Cross-repo mounting
  defp dispatch(
         %{method: "POST", query_params: %{"mount" => mount, "from" => from}} = conn,
         :blobs_uploads,
         registry,
         repo,
         _id,
         ctx
       ) do
    with {:ok, location} <- Registry.mount_blob(registry, repo, mount, from, ctx) do
      case String.match?(location, ~r{/blobs/uploads/}) do
        true ->
          conn
          |> put_resp_header("location", location)
          |> send_resp(202, "")

        false ->
          conn
          |> put_resp_header("location", location)
          |> send_resp(201, "")
      end
    end
  end

  # Monolithic POST
  defp dispatch(
         %{method: "POST", query_params: %{"digest" => digest}} = conn,
         :blobs_uploads,
         registry,
         repo,
         _id,
         ctx
       ) do
    case Registry.initiate_blob_upload(registry, repo, ctx) do
      {:ok, location} ->
        upload_id = location |> String.split("/") |> List.last()
        chunk = conn.assigns[:oci_blob_chunk]

        case Registry.upload_blob_chunk(
               registry,
               repo,
               upload_id,
               chunk,
               nil,
               ctx
             ) do
          {:ok, _, _} ->
            :ok

          # Swallowed error: https://github.com/massdriver-cloud/oci/issues/12
          err ->
            err
        end

        case Registry.complete_blob_upload(
               registry,
               repo,
               upload_id,
               digest,
               ctx
             ) do
          {:ok, location} ->
            conn
            |> put_resp_header("location", location)
            |> send_resp(201, "")

          err ->
            err
        end

      err ->
        err
    end
  end

  # Initiate a chunked blob upload session
  defp dispatch(%{method: "POST"} = conn, :blobs_uploads, registry, repo, _id, ctx) do
    with {:ok, location} <- Registry.initiate_blob_upload(registry, repo, ctx) do
      conn
      |> put_resp_header("location", location)
      |> send_resp(202, "")
    end
  end

  # https://github.com/opencontainers/distribution-spec/pull/576
  # PR to fix conformance test suite to properly test Content-Range requirement
  # for PATCH requests as specified in the spec. The spec requires Content-Range
  # for PATCH requests to ensure ordered chunk uploads, but the test suite
  # incorrectly omits this requirement. The spec requires:
  # - Content-Range header is required for PATCH requests
  # - Must be inclusive on both ends (e.g. "0-1023")
  # - First chunk must begin with 0
  # - Must match regex ^[0-9]+-[0-9]+$
  defp dispatch(%{method: "PATCH"} = conn, :blobs_uploads, registry, repo, uuid, ctx) do
    content_range = conn |> get_req_header("content-range") |> List.first()

    case content_range do
      nil ->
        error_resp(
          conn,
          :BLOB_UPLOAD_INVALID,
          %{reason: "Content-Range header is required for PATCH requests"}
        )

      _ ->
        chunk = conn.assigns[:oci_blob_chunk]

        case Registry.upload_blob_chunk(registry, repo, uuid, chunk, content_range, ctx) do
          {:ok, location, range} ->
            conn
            |> put_resp_header("location", location)
            |> put_resp_header("range", range)
            |> send_resp(202, "")

          err ->
            err
        end
    end
  end

  defp dispatch(%{method: "GET"} = conn, :blobs_uploads, registry, repo, uuid, ctx) do
    with {:ok, location, range} <- Registry.get_blob_upload_status(registry, repo, uuid, ctx) do
      conn
      |> put_resp_header("location", location)
      |> put_resp_header("range", range)
      |> send_resp(204, "")
    end
  end

  # The closing `PUT` request MUST include the `<digest>` of the whole blob (not the final chunk) as a query parameter.
  defp dispatch(%{method: "PUT"} = conn, :blobs_uploads, registry, repo, uuid, ctx) do
    digest = conn.query_params["digest"]

    # Must have a content-length, it may be 0 depending on if a final chunk is being uploaded or not with the digest.
    with :ok <- maybe_upload_final_chunk(conn, registry, repo, uuid, ctx),
         {:ok, location} <- Registry.complete_blob_upload(registry, repo, uuid, digest, ctx) do
      conn
      |> put_resp_header("location", location)
      |> send_resp(201, "")
    end
  end

  defp dispatch(%{method: "DELETE"} = conn, :blobs_uploads, registry, repo, uuid, ctx) do
    with :ok <- Registry.cancel_blob_upload(registry, repo, uuid, ctx) do
      send_resp(conn, 204, "")
    end
  end

  # Cowboy replaces Content-Length with the size of the body passed to send_resp, so an
  # empty HEAD reply would say 0. Starting a streamed reply keeps the header as set.
  defp dispatch(%{method: "HEAD"} = conn, :blobs, registry, repo, digest, ctx) do
    with {:ok, size} <- Registry.blob_size(registry, repo, digest, ctx) do
      conn
      |> put_resp_header("docker-content-digest", digest)
      |> put_resp_header("content-length", "#{size}")
      |> send_chunked(200)
    end
  end

  # Blobs are addressed by digest, so the requested digest is the digest of the body.
  defp dispatch(%{method: "GET"} = conn, :blobs, registry, repo, digest, ctx) do
    with {:ok, content} <- Registry.get_blob(registry, repo, digest, ctx) do
      conn
      |> put_resp_header("docker-content-digest", digest)
      |> put_resp_header("content-length", "#{byte_size(content)}")
      |> send_resp(200, content)
    end
  end

  defp dispatch(%{method: "DELETE"} = conn, :blobs, registry, repo, digest, ctx) do
    with :ok <- Registry.delete_blob(registry, repo, digest, ctx) do
      send_resp(conn, 202, "")
    end
  end

  defp dispatch(%{method: "GET"} = conn, :referrers, registry, repo, digest, ctx) do
    filters =
      case conn.query_params["artifactType"] do
        nil -> %{}
        artifact_type -> %{"artifactType" => artifact_type}
      end

    with {:ok, referrers} <- Registry.list_referrers(registry, repo, digest, filters, ctx) do
      index = %{
        "schemaVersion" => 2,
        "mediaType" => "application/vnd.oci.image.index.v1+json",
        "manifests" => referrers
      }

      conn =
        if filters["artifactType"] do
          put_resp_header(conn, "oci-filters-applied", "artifactType")
        else
          conn
        end

      conn
      |> put_resp_header("content-type", "application/vnd.oci.image.index.v1+json")
      |> send_resp(200, Jason.encode!(index))
    end
  end

  defp dispatch(%{method: "PUT"} = conn, :manifests, registry, repo, reference, ctx) do
    manifest = conn.params
    raw_manifest = conn.assigns[:oci_raw_manifest]
    manifest_digest = conn.assigns[:oci_digest]

    with :ok <-
           Registry.store_manifest(
             registry,
             repo,
             reference,
             manifest,
             raw_manifest,
             manifest_digest,
             ctx
           ) do
      conn
      |> maybe_set_oci_subject(manifest)
      |> put_resp_header("location", Registry.manifests_reference_path(repo, reference))
      |> put_resp_header("docker-content-digest", manifest_digest)
      |> send_resp(201, "")
    end
  end

  # HEAD passes the manifest as the body so servers that derive Content-Length from
  # the body (Cowboy) send the manifest's size. Plug adapters drop the body on HEAD.
  defp dispatch(%{method: method} = conn, :manifests, registry, repo, reference, ctx)
       when method in ["GET", "HEAD"] do
    with {:ok, manifest, content_type} <- Registry.get_manifest(registry, repo, reference, ctx) do
      conn
      |> put_resp_header("content-type", content_type)
      |> put_resp_header("docker-content-digest", "sha256:" <> Registry.sha256(manifest))
      |> put_resp_header("content-length", "#{byte_size(manifest)}")
      |> send_resp(200, manifest)
    end
  end

  defp dispatch(%{method: "DELETE"} = conn, :manifests, registry, repo, reference, ctx) do
    with :ok <- Registry.delete_manifest(registry, repo, reference, ctx) do
      conn
      |> put_status(202)
      |> send_resp(202, "")
    end
  end

  defp dispatch(conn, _endpoint, _registry, _repo, _id, _ctx) do
    method = conn.method
    path = conn.request_path

    {:error, :UNSUPPORTED, %{method: method, path: path}}
  end

  defp maybe_set_oci_subject(conn, manifest) do
    case get_in(manifest, ["subject", "digest"]) do
      nil -> conn
      subject_digest -> put_resp_header(conn, "oci-subject", subject_digest)
    end
  end

  defp pagination(params) do
    n = if params["n"], do: String.to_integer(params["n"]), else: nil
    last = params["last"]

    %Pagination{n: n, last: last}
  end

  defp error_resp(conn, code, details) do
    error = OCI.Error.init(code, details)
    body = %{errors: [error]} |> Jason.encode!()

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(error.http_status, body)
  end

  defp maybe_upload_final_chunk(conn, registry, repo, uuid, ctx) do
    # The closing PUT may have no body and no Content-Length header when the
    # final chunk was uploaded earlier via PATCH (spec: "Content-Length: <length
    # of chunk, if present>" and "OPTIONAL: <final chunk byte stream>").
    content_length =
      case get_req_header(conn, "content-length") do
        [val | _] -> String.to_integer(val)
        [] -> 0
      end

    case content_length do
      0 ->
        :ok

      _ ->
        case Registry.upload_blob_chunk(
               registry,
               repo,
               uuid,
               conn.assigns[:oci_blob_chunk],
               nil,
               ctx
             ) do
          {:ok, _, _} -> :ok
          {:error, reason, details} -> {:error, reason, details}
        end
    end
  end
end
