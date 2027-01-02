"""Pack a data snapshot and its viewer for use without a server."""
from pathlib import Path
import sys

template, d3, license_text, graph, ui, data = (Path(arg).read_text() for arg in sys.argv[1:])
d3 = "/* D3 license\n" + license_text + "*/\n" + d3
print(template.replace("@SCRIPTS@", "\n".join([d3, graph, ui]))
      .replace("@DATA@", data.replace("<", "\\u003c")))
