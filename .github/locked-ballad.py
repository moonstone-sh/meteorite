"""Print the Ballad version for this project's runtime on the specified CI target."""
from pathlib import Path
import sys
import tomllib

# A v3 lock can contain older Ballad realizations for other hosts or runtimes.
# Moonstone 0.13's lock package get looks up the package by name alone.
target = sys.argv[1]
runtime = tomllib.loads(Path("moonstone.toml").read_text(encoding="utf-8"))["interpreter"]
lock = tomllib.loads(Path("moonstone.lock").read_text(encoding="utf-8"))
versions = {
    package["version"]
    for profile in lock["profile"]
    if profile["target"] == target
    and profile["runtime"] == "moonstone/" + runtime["name"]
    and profile["lua_abi"] == runtime["abi"]
    for package in profile["packages"]
    if package["name"] == "moonstone/ballad"
}
if len(versions) != 1:
    sys.exit(f"Expected one Ballad version for {target} and {runtime['name']}, got {sorted(versions)}")
print(versions.pop())
