locals_without_parens = [
  tool: 2,
  tool: 3,
  tool: 4,
  prompt: 2,
  prompt: 3,
  resource: 2,
  resource: 3,
  resource: 4,
  skill: 2,
  skill: 3,
  agent: 2,
  agent: 3,
  embed_skills: 1,
  mount_runtime_tools: 1,
  mount_dev_tools: 1,
  input_schema: 1,
  field: 2,
  field: 3,
  field: 4
]

[
  locals_without_parens: locals_without_parens,
  export: [locals_without_parens: locals_without_parens],
  import_deps: [:phoenix],
  inputs: ["{mix,.formatter}.exs", "{config,lib,test}/**/*.{ex,exs}"]
]
