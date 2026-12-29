# Public reference for the REST API (no sign-in: it holds no data). The same
# content as HTML (/docs/api), Markdown for AI agents (/docs/api.md and
# /llms.txt) and OpenAPI 3.1 (/api/v1/openapi.json), all built from ApiDocs.
class ApiDocsController < ApplicationController
  allow_unauthenticated_access

  def show
    @base = base_url
    @endpoints = ApiDocs::ENDPOINTS
    respond_to do |format|
      format.html
      format.md { render plain: ApiDocs.markdown(@base), content_type: "text/markdown; charset=utf-8" }
    end
  end

  def llms
    render plain: ApiDocs.markdown(base_url), content_type: "text/markdown; charset=utf-8"
  end

  def openapi
    render json: ApiDocs.openapi(base_url)
  end

  private

  def base_url = "#{request.base_url}#{request.script_name}"
end
