import json
import subprocess
import sys

assert json.loads(subprocess.check_output([sys.argv[1], "--version"]))["version"] == "0.1.0"
