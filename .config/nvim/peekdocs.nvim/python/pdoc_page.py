# /// script
# requires-python = ">=3.15"
# dependencies = ["pdoc>=16,<17"]
# ///
"""Looks up pdoc's documentation for the definition that adapters/python.lua finds under the cursor.

It starts in its own environment, which has pdoc, then runs again with the project's Python, which has the project's
packages. pdoc imports the module it documents, so this runs the project's code. When a module can't
be imported, it shows what the file itself says.
"""

import ast
import json
import os
import pathlib
import re
import signal
import socketserver
import sys
import threading
from dataclasses import dataclass

import_paths = json.loads(os.environ.get("PYTHON_DOCS_PATHS", "[]"))
sys.path[0:1] = [os.getcwd(), os.path.join(os.getcwd(), "src")]
sys.path.extend(import_paths)

import pdoc  # noqa: E402 - the project's Python only finds it on the paths above
from pdoc import doc, docstrings, web  # noqa: E402

_QUALIFIER = re.compile(r"(?<![\"'\w.])(?:[A-Za-z_]\w*\.)+(?=[A-Za-z_])")
_STUBS = re.compile(r".*/(?:stdlib|stubs/[^/]+)/")
_ROLE = re.compile(r":[\w:]+:`[~.]?(?:_\w+\.)?([^`<]+?)(?: <[^`]*>)?`")
_TIMEOUT_SECONDS = 20


@dataclass
class _Target:
    """A place the language server says a name is defined."""

    path: str
    line: int
    """Counted from 1, or 0 for the whole module."""


@dataclass
class _Symbol:
    """Something pdoc can document."""

    module: str
    name: str
    """Its name inside the module, such as Order.total. Empty for the module itself."""
    path: pathlib.Path


def _module(path: pathlib.Path) -> str:
    """The name a file is imported by."""
    file = path.with_suffix("")
    if file.name == "__init__":
        file = file.parent

    stub = _STUBS.match(str(file)) if path.suffix == ".pyi" else None
    roots = [pathlib.Path(stub[0])] if stub else [pathlib.Path(root) for root in sys.path if root]
    names = [file.relative_to(root).parts for root in roots if file.is_relative_to(root) and file != root]
    if not names:
        sys.exit(f"{path} isn't on the project's import path")

    return ".".join(min(names, key=len)).replace("-stubs", "")


def _assigned(node: ast.AST) -> list[ast.expr]:
    if isinstance(node, ast.Assign):
        return node.targets

    return [node.target] if isinstance(node, ast.AnnAssign) else []


def _name_at(node: ast.AST, line: int, classes: tuple[str, ...], *, is_local: bool = False) -> str:
    """The full name of what's defined on a line, or nothing for a local variable."""
    for child in ast.iter_child_nodes(node):
        if isinstance(child, ast.ClassDef | ast.FunctionDef | ast.AsyncFunctionDef):
            if child.lineno == line:
                return "" if is_local else ".".join((*classes, child.name))

            is_class = isinstance(child, ast.ClassDef)
            found = _name_at(child, line, (*classes, child.name) if is_class else classes, is_local=is_local or not is_class)
        else:
            names = [_variable(target, is_local=is_local) for target in _assigned(child) if target.lineno == line]
            found = ".".join((*classes, names[0])) if names and names[0] else _name_at(child, line, classes, is_local=is_local)

        if found:
            return found

    return ""


def _variable(target: ast.expr, *, is_local: bool) -> str:
    if isinstance(target, ast.Attribute) and isinstance(target.value, ast.Name) and target.value.id == "self":
        return target.attr

    return target.id if isinstance(target, ast.Name) and not is_local else ""


def _symbol(targets: list[_Target]) -> _Symbol:
    """The first target that isn't a local variable."""
    for target in targets:
        path = pathlib.Path(target.path)
        if not target.line:
            return _Symbol(_module(path), "", path)

        name = _name_at(ast.parse(path.read_bytes()), target.line, ())
        if name:
            return _Symbol(_module(path), name, path)

    sys.exit("pdoc has nothing on this name")


def _short(code: str) -> str:
    """Code without the modules its names come from."""
    return _QUALIFIER.sub("", code)


def _documentation(item: doc.Doc) -> str:
    module = sys.modules.get(item.modulename)
    text = docstrings.convert(item.docstring, getattr(module, "__docformat__", None) or "markdown", item.source_file)
    return _ROLE.sub(r"`\1`", text).strip()


def _summary(item: doc.Doc) -> list[str]:
    """An item's line in a list, then its documentation."""
    if isinstance(item, doc.Variable):
        annotation = _short(item.annotation_str.removeprefix(":").strip())
        default = "" if "Undefined" in item.default_value_str else item.default_value_str.removeprefix(" = ")
        code = f"{item.name}: {annotation}" if annotation else item.name
        code += f" = {default}" if default and len(default) < 40 else ""
    elif isinstance(item, doc.Function):
        code = f"{item.name}{_short(' '.join(str(item.signature).split()))}"
    else:
        code = f"class {item.name}"

    text = _documentation(item) if isinstance(item, doc.Variable) else _documentation(item).partition("\n\n")[0]
    return [f"- `{code}`", *(f"  {line}" for line in text.splitlines())]


def _section(title: str, items: list[doc.Doc]) -> list[str]:
    public = [item for item in items if not item.name.startswith("_")]
    return ["", f"## {title}", "", *(line for item in public for line in _summary(item))] if public else []


def _page(item: doc.Doc) -> list[str]:
    """An item's documentation, as Markdown."""
    lines = _documentation(item).splitlines()
    if isinstance(item, doc.Module):
        return [*lines, *_section("Contents", item.own_members)]

    if isinstance(item, doc.Variable):
        return _summary(item)

    if isinstance(item, doc.Function):
        return ["```python", *_short(f"{item.funcdef} {item.name}{item.signature}: ...").splitlines(), "```", *lines]

    assert isinstance(item, doc.Class)
    bases = ", ".join(name.rpartition(".")[2] for _, name, _ in item.bases)
    page = ["```python", f"class {item.qualname}({bases})" if bases else f"class {item.qualname}", "```", *lines]
    page += _section("Fields", [member for member in item.own_members if isinstance(member, doc.Variable)])
    page += _section("Methods", [member for member in item.own_members if not isinstance(member, doc.Variable)])
    for (module, name), members in item.inherited_members.items():
        page += _section(f"From {name}", members) if module != "builtins" else []

    return page


def _written(node: ast.stmt) -> list[str]:
    """A definition's line in a list, then its docstring."""
    if isinstance(node, ast.ClassDef):
        code = f"class {node.name}"
    elif isinstance(node, ast.FunctionDef | ast.AsyncFunctionDef):
        code = _header(node).partition(" ")[2] if isinstance(node, ast.FunctionDef) else _header(node)
    else:
        return [f"- `{_short(ast.unparse(node))}`"]

    text = (ast.get_docstring(node) or "").partition("\n\n")[0]
    return [f"- `{code}`", *(f"  {line}" for line in text.splitlines())]


def _header(node: ast.FunctionDef | ast.AsyncFunctionDef) -> str:
    keyword = "async def" if isinstance(node, ast.AsyncFunctionDef) else "def"
    returns = f" -> {ast.unparse(node.returns)}" if node.returns else ""
    return _short(f"{keyword} {node.name}({ast.unparse(node.args)}){returns}")


def _outline(symbol: _Symbol) -> list[str]:
    """What the file says about a symbol, without importing it."""
    node: ast.AST = ast.parse(symbol.path.read_bytes())
    for name in filter(None, symbol.name.split(".")):
        named = [child for child in ast.walk(node) if getattr(child, "name", "") == name and isinstance(child, ast.stmt)]
        if not named:
            sys.exit(f"{symbol.name} is only known once {symbol.module} is imported")

        node = named[0]

    page = []
    if isinstance(node, ast.FunctionDef | ast.AsyncFunctionDef):
        page = ["```python", f"{_header(node)}: ...", "```"]
    elif isinstance(node, ast.ClassDef):
        bases = ", ".join(_short(ast.unparse(base)) for base in node.bases)
        page = ["```python", f"class {symbol.name}({bases})" if bases else f"class {symbol.name}", "```"]

    if isinstance(node, ast.Module | ast.ClassDef | ast.FunctionDef | ast.AsyncFunctionDef):
        page += (ast.get_docstring(node) or "").splitlines()

    if isinstance(node, ast.Module | ast.ClassDef):
        definitions = (ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef, ast.AnnAssign)
        members = [child for child in node.body if isinstance(child, definitions)]
        public = [child for child in members if not (getattr(child, "name", "") or ast.unparse(child)).startswith("_")]
        page += ["", "## Contents", "", *(line for child in public for line in _written(child))] if public else []

    return page


def _show(targets: list[_Target]) -> None:
    """Prints what the popup shows."""
    signal.alarm(_TIMEOUT_SECONDS)
    symbol = _symbol(targets)
    try:
        module = doc.Module.from_name(symbol.module)
    except RuntimeError as error:
        reason = " ".join(str(error.__cause__ or error).split())
        page = [*_outline(symbol), "", f"*Read from the file, because it can't be imported: {reason}*"]
        print(json.dumps({"module": symbol.module, "name": symbol.name, "lines": page}))
        return

    item = module.get(symbol.name) if symbol.name else module
    if not item:
        sys.exit(f"pdoc has nothing on {symbol.module}.{symbol.name}")

    print(json.dumps({"module": symbol.module, "name": symbol.name, "lines": _page(item)}))


class _Server(web.DocServer):
    """pdoc's server, without the lookup of its own host name, which takes half a minute on some Macs."""

    def server_bind(self) -> None:
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = "localhost", self.server_address[1]


def _exit_with_editor() -> None:
    """Stops the server once Neovim closes its end of the pipe, however Neovim exits."""
    sys.stdin.read()
    os._exit(0)


def _serve(module: str) -> None:
    """Serves a module's page, which reloads when the file changes, and prints its address."""
    server = _Server(("localhost", 0), [module])
    threading.Thread(target=_exit_with_editor, daemon=True).start()
    print(f"http://localhost:{server.server_port}/{module.replace('.', '/')}.html", flush=True)
    server.serve_forever()


def _main() -> None:
    request = json.loads(sys.argv[1])
    if "PYTHON_DOCS_PATHS" not in os.environ:
        python = pathlib.Path(request["root"], ".venv", "bin", "python")
        packages = str(pathlib.Path(pdoc.__file__).parent.parent)
        environment = {**os.environ, "PYTHON_DOCS_PATHS": json.dumps([*request["paths"], packages]), "PYTHONDONTWRITEBYTECODE": "1"}
        os.chdir(request["root"])
        interpreter = str(python) if python.exists() else sys.executable
        os.execve(interpreter, [interpreter, __file__, sys.argv[1]], environment)

    if "serve" in request:
        _serve(request["serve"])
    else:
        _show([_Target(**target) for target in request["targets"]])


if __name__ == "__main__":
    _main()
