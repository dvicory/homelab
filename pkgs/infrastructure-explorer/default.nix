{
  runCommand,
  fetchurl,
  python3,
  documents,
}:
let
  d3 = fetchurl {
    url = "https://registry.npmjs.org/d3/-/d3-7.9.0.tgz";
    hash = "sha256-fjZgVxCiulSEZ5fIxtiIkRNBshWuUyV9wypJoLgkNV4=";
  };
in
runCommand "infrastructure-explorer" { nativeBuildInputs = [ python3 ]; } ''
  mkdir -p "$out"
  tar xzf ${d3} package/dist/d3.min.js package/LICENSE
  cp package/LICENSE "$out/D3-LICENSE"
  python3 ${./bundle.py} ${./index.html} package/dist/d3.min.js package/LICENSE ${./graph.js} ${./explorer.js} ${documents}/infrastructure.json > "$out/index.html"
''
