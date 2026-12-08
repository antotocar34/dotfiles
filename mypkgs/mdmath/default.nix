# mdmath: render a markdown file with LaTeX math to HTML (KaTeX from a CDN) and open it in a
# native WebKit overlay beside the current Rex pane (`leaf browser --overlay`), or in the default
# browser outside Rex. Leaf's own markdown reader draws math on the cell grid, which can't line
# inline formulas up with text, and its in-terminal browser renders at 1x in Rex.
{ python3, runCommand }:
let
  py = python3.withPackages (ps: [ ps.markdown-it-py ps.mdit-py-plugins ]);
in
runCommand "mdmath" { meta.mainProgram = "mdmath"; } ''
  install -Dm755 ${./mdmath.py} $out/bin/mdmath
  substituteInPlace $out/bin/mdmath --replace-fail "#!/usr/bin/env python3" "#!${py}/bin/python3"
''
