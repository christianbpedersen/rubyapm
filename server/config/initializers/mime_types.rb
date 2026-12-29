# Markdown for the AI-friendly API docs (/docs/api.md).
Mime::Type.register "text/markdown", :md unless Mime::Type.lookup_by_extension(:md)
