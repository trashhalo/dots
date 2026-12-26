# /// script
# requires-python = ">=3.15"
# dependencies = ["pygls>=2.1,<3"]
# ///
"""A language server that describes how to show Python in our house style, whatever its formatting on disk.

Inlay hints name the module an imported name comes from, and what a function uses on its untyped parameters.
Hover says the same for any name. Folding ranges cover blocks, docstrings and runs of comments. Blank lines and dimming
have no LSP equivalent, so they go out in a python/decorations notification, which after/ftplugin/python.lua draws.
It only parses files; it never runs them.
"""

import ast
import functools
import io
import itertools
import json
import os
import pathlib
import re
import sys
import sysconfig
import tokenize
import tomllib
from collections.abc import Iterator
from dataclasses import dataclass, field

from lsprotocol import types
from pygls import exceptions
from pygls.lsp import server as lsp

_Position = tuple[int, int]

_DIRECTIVE = re.compile(r"#(!|\s*(type:|noqa\b|pragma\b|fmt:|ruff:|ty:|mypy:|pyright:|pylint:|isort:|nosec\b|%%)|.*coding[:=])")
_EXEMPT = {"typing", "collections.abc", "typing_extensions", "__future__"}
_COMPREHENSIONS = (ast.ListComp, ast.SetComp, ast.DictComp, ast.GeneratorExp)
_HINT_LENGTH = 60
_REPAIRS = 3


@dataclass
class _Shape:
    """What the code does with a value."""

    members: dict[str, "_Shape"] = field(default_factory=dict)
    """What it reaches on the value, such as .name, ["id"] or .save()."""
    notes: list[str] = field(default_factory=list)
    """Other things it does, such as passing the value on."""
    always: bool = False
    """False when every use is in a branch that may not run."""


@dataclass
class _Binding:
    """One place that gives a name its value."""

    name: str
    start: _Position
    """Where the name is written."""
    effective: _Position
    """Where the new value starts to apply."""
    path: tuple[int, ...]
    """The branches it's in, outermost first."""
    origin: str = ""
    """The module a from-import takes it from."""
    is_variable: bool = True
    shape: _Shape = field(default_factory=_Shape)


@dataclass
class _Scope:
    """The names bound in a module, class, function or comprehension."""

    label: str
    parent: "_Scope | None" = None
    is_class: bool = False
    bindings: dict[str, list[_Binding]] = field(default_factory=dict)
    elsewhere: dict[str, "_Scope"] = field(default_factory=dict)
    """Names declared global or nonlocal, with the scope they belong to."""


@dataclass
class _Use:
    """One place that reads a name."""

    node: ast.Name
    scope: _Scope
    path: tuple[int, ...]


@dataclass
class _Parameter:
    """An untyped parameter."""

    binding: _Binding
    after: _Position
    """Where its hint goes."""
    separator: str


def _start(node: ast.expr | ast.stmt | ast.arg) -> _Position:
    return node.lineno - 1, node.col_offset


def _end(node: ast.expr | ast.stmt | ast.arg) -> _Position:
    return (node.end_lineno or node.lineno) - 1, node.end_col_offset or 0


def _is_any(annotation: ast.expr) -> bool:
    return ast.unparse(annotation) in ("Any", "typing.Any")


class _Names(ast.NodeVisitor):
    """Collects every binding and use in a file, by scope."""

    def __init__(self, tree: ast.Module) -> None:
        self.parents = {child: node for node in ast.walk(tree) for child in ast.iter_child_nodes(node)}
        self.module = _Scope("this module")
        self.uses: list[_Use] = []
        self.parameters: list[_Parameter] = []
        self.origins: set[str] = set()
        self.meanings: dict[str, set[str]] = {}
        """What each name stands for, anywhere in the file: a module's full name, or nothing for anything else."""
        self._scope = self.module
        self._path: tuple[int, ...] = ()
        self._branches = 0
        self.visit(tree)

    def _bind(
        self, name: str, start: _Position, effective: _Position, *, origin: str = "", module: str = "", is_variable: bool = True
    ) -> _Binding:
        binding = _Binding(name, start, effective, self._path, origin, is_variable)
        scope = self._scope.elsewhere.get(name, self._scope)
        scope.bindings.setdefault(name, []).append(binding)
        self.meanings.setdefault(name, set()).add(module or origin.replace(":", "."))
        return binding

    def _visit_all(self, nodes: list[ast.expr] | list[ast.stmt] | list[ast.expr | None]) -> None:
        for node in nodes:
            if node:
                self.visit(node)

    def _branch(self, nodes: list[ast.expr] | list[ast.stmt]) -> None:
        """Visits code that may not run."""
        outer = self._path
        self._branches += 1
        self._path = (*outer, self._branches)
        self._visit_all(nodes)
        self._path = outer

    def _function(
        self, node: ast.FunctionDef | ast.AsyncFunctionDef | ast.Lambda, name: str, body: list[ast.expr] | list[ast.stmt]
    ) -> None:
        arguments = node.args
        self._visit_all([*arguments.defaults, *arguments.kw_defaults])
        outer, outer_path = self._scope, self._path
        self._scope = _Scope(name, outer)
        self._branches += 1
        self._path = (*outer_path, self._branches)
        positional = [*arguments.posonlyargs, *arguments.args]
        everything = [*positional, arguments.vararg, *arguments.kwonlyargs, arguments.kwarg]
        for argument in everything:
            if argument is None:
                continue

            binding = self._bind(argument.arg, _start(argument), _start(argument))
            is_receiver = outer.is_class and positional and argument is positional[0]
            if isinstance(node, ast.Lambda) or is_receiver:
                continue

            if argument.annotation is None:
                self.parameters.append(_Parameter(binding, _end(argument), ": "))
            elif _is_any(argument.annotation):
                self.parameters.append(_Parameter(binding, _end(argument), " "))

        self._visit_all(body)
        self._scope, self._path = outer, outer_path

    def _definition(self, node: ast.FunctionDef | ast.AsyncFunctionDef) -> None:
        self._bind(node.name, _start(node), _start(node), is_variable=False)
        self._visit_all(node.decorator_list)
        arguments = node.args
        for argument in [*arguments.posonlyargs, *arguments.args, arguments.vararg, *arguments.kwonlyargs, arguments.kwarg]:
            if argument and argument.annotation:
                self.visit(argument.annotation)

        if node.returns:
            self.visit(node.returns)

        self._function(node, f"{node.name}()", node.body)

    def visit_FunctionDef(self, node: ast.FunctionDef) -> None:
        self._definition(node)

    def visit_AsyncFunctionDef(self, node: ast.AsyncFunctionDef) -> None:
        self._definition(node)

    def visit_Lambda(self, node: ast.Lambda) -> None:
        self._function(node, "this lambda", [node.body])

    def visit_ClassDef(self, node: ast.ClassDef) -> None:
        self._bind(node.name, _start(node), _start(node), is_variable=False)
        self._visit_all([*node.decorator_list, *node.bases, *(keyword.value for keyword in node.keywords)])
        outer = self._scope
        self._scope = _Scope(node.name, outer, is_class=True)
        self._visit_all(node.body)
        self._scope = outer

    def _comprehension(self, node: ast.ListComp | ast.SetComp | ast.DictComp | ast.GeneratorExp) -> None:
        self.visit(node.generators[0].iter)
        outer = self._scope
        self._scope = _Scope(outer.label, outer)
        for index, generator in enumerate(node.generators):
            if index:
                self.visit(generator.iter)

            self.visit(generator.target)
            self._visit_all(generator.ifs)

        self._visit_all([node.key, node.value] if isinstance(node, ast.DictComp) else [node.elt])
        self._scope = outer

    def generic_visit(self, node: ast.AST) -> None:
        if isinstance(node, _COMPREHENSIONS):
            self._comprehension(node)
        else:
            super().generic_visit(node)

    def visit_Import(self, node: ast.Import) -> None:
        for alias in node.names:
            name = alias.asname or alias.name.partition(".")[0]
            self._bind(name, _start(node), _end(node), module=alias.name if alias.asname else name, is_variable=False)

    def visit_ImportFrom(self, node: ast.ImportFrom) -> None:
        for alias in node.names:
            origin = "." * node.level + (node.module or "")
            self.origins.add(f"{origin}:{alias.name}")
            self._bind(alias.asname or alias.name, _start(node), _end(node), origin=f"{origin}:{alias.name}", is_variable=False)

    def visit_Global(self, node: ast.Global) -> None:
        self._scope.elsewhere.update(dict.fromkeys(node.names, self.module))

    def visit_Nonlocal(self, node: ast.Nonlocal) -> None:
        for name in node.names:
            scope = self._scope.parent
            while scope and scope.parent and (scope.is_class or name not in scope.bindings):
                scope = scope.parent

            self._scope.elsewhere[name] = scope or self.module

    def visit_Name(self, node: ast.Name) -> None:
        if isinstance(node.ctx, ast.Load):
            self.uses.append(_Use(node, self._scope, self._path))
            return

        self._bind(node.id, _start(node), self._effective(node))

    def _effective(self, node: ast.Name) -> _Position:
        """Where an assignment to a name takes effect: after the value it's given, which may still read the old one."""
        parent = self.parents[node]
        while isinstance(parent, (ast.Tuple, ast.List, ast.Starred)):
            parent = self.parents[parent]

        if isinstance(parent, (ast.Assign, ast.AnnAssign, ast.AugAssign, ast.NamedExpr)):
            return _end(parent)

        return _end(parent.iter) if isinstance(parent, (ast.For, ast.AsyncFor)) else _end(node)

    def visit_AugAssign(self, node: ast.AugAssign) -> None:
        self.visit(node.value)
        if not isinstance(node.target, ast.Name):
            self.visit(node.target)

    def visit_ExceptHandler(self, node: ast.ExceptHandler) -> None:
        if node.type:
            self.visit(node.type)

        if node.name:
            position = (node.lineno - 1, node.col_offset)
            self._bind(node.name, position, position)

        self._visit_all(node.body)

    def visit_MatchAs(self, node: ast.MatchAs) -> None:
        self.generic_visit(node)
        if node.name:
            position = (node.lineno - 1, node.col_offset)
            self._bind(node.name, position, position)

    def visit_MatchStar(self, node: ast.MatchStar) -> None:
        if node.name:
            position = (node.lineno - 1, node.col_offset)
            self._bind(node.name, position, position)

    def visit_If(self, node: ast.If) -> None:
        self.visit(node.test)
        self._branch(node.body)
        self._branch(node.orelse)

    def visit_IfExp(self, node: ast.IfExp) -> None:
        self.visit(node.test)
        self._branch([node.body])
        self._branch([node.orelse])

    def visit_BoolOp(self, node: ast.BoolOp) -> None:
        self.visit(node.values[0])
        self._branch(node.values[1:])

    def visit_Try(self, node: ast.Try) -> None:
        self._visit_all(node.body)
        for handler in node.handlers:
            outer = self._path
            self._branches += 1
            self._path = (*outer, self._branches)
            self.visit(handler)
            self._path = outer

        self._visit_all(node.orelse)
        self._visit_all(node.finalbody)

    def visit_Match(self, node: ast.Match) -> None:
        self.visit(node.subject)
        for case in node.cases:
            outer = self._path
            self._branches += 1
            self._path = (*outer, self._branches)
            self.visit(case)
            self._path = outer


def _bindings(use: _Use) -> list[_Binding]:
    """Every binding of the name a use reads, in the scope that owns it."""
    name = use.node.id
    scope: _Scope | None = use.scope.elsewhere.get(name, use.scope)
    while scope:
        if name in scope.bindings and (scope is use.scope or not scope.is_class):
            return scope.bindings[name]

        scope = scope.parent

    return []


def _binding(use: _Use) -> _Binding | None:
    """The binding a use most likely reads: the last one before it."""
    found = _bindings(use)
    before = [binding for binding in found if binding.effective <= _start(use.node)]
    return max(before, key=lambda binding: binding.effective) if before else next(iter(found), None)


def _describe(use: _Use, shape: _Shape, always: bool, parents: dict[ast.AST, ast.AST]) -> None:
    """Adds one use of a value to its shape, following chains such as user.team.id."""
    node: ast.AST = use.node
    shape.always |= always
    while True:
        parent = parents[node]
        match parent:
            case ast.Attribute(attr=name) if isinstance(caller := parents[parent], ast.Call) and caller.func is parent:
                shape.members.setdefault(f".{name}()", _Shape()).always |= always
                return
            case ast.Attribute(attr=name):
                shape = shape.members.setdefault(f".{name}", _Shape())
            case ast.Subscript(value=value, slice=ast.Constant(value=str(key))) if value is node:
                shape = shape.members.setdefault(f"[{json.dumps(key)}]", _Shape())
            case _:
                break

        shape.always |= always
        node = parent

    note = ""
    match parent:
        case ast.Call(func=func) if func is node:
            note = "called"
        case ast.Call(func=func):
            note = f"passed to `{ast.unparse(func)}()`"
        case ast.keyword() if isinstance(call := parents[parent], ast.Call):
            note = f"passed to `{ast.unparse(call.func)}()`"
        case ast.For(iter=value) | ast.AsyncFor(iter=value) | ast.comprehension(iter=value) if value is node:
            note = "looped over"

    if note and note not in shape.notes:
        shape.notes.append(note)


def _summary(shape: _Shape) -> str:
    """A shape on one line: {name, email?, team: {id}, save()}."""
    parts = []
    for label, member in shape.members.items():
        name = label.removeprefix(".").strip("[]") + ("" if member.always else "?")
        parts.append(f"{name}: {_summary(member)}" if member.members else name)

    return "{" + ", ".join(parts) + "}"


def _shortened(shape: _Shape) -> str:
    text = _summary(shape)
    return text if len(text) <= _HINT_LENGTH else text[: _HINT_LENGTH - 1].rstrip(", ") + "…"


def _details(shape: _Shape, prefix: str = "") -> Iterator[str]:
    """A shape as a list, one line for each thing the code uses."""
    where = "" if shape.always else " in some branches"
    for note in shape.notes:
        yield f"- `{prefix}` {note}{where}" if prefix else f"- {note}{where}"

    for label, member in shape.members.items():
        path = f"{prefix}{label}"
        if not member.members and not member.notes:
            yield f"- `{path}`" + ("" if member.always else " in some branches")

        yield from _details(member, path)


@functools.cache
def _entries(folder: pathlib.Path) -> frozenset[str]:
    """A folder's contents. Listed, since checking a path would ignore case on a Mac."""
    return frozenset(os.listdir(folder)) if folder.is_dir() else frozenset()


def _members(folder: pathlib.Path) -> Iterator[pathlib.Path]:
    """The packages in a folder's uv workspace, if it has one."""
    if "pyproject.toml" not in _entries(folder):
        return

    try:
        settings = tomllib.loads((folder / "pyproject.toml").read_text())
    except ValueError:
        return

    for pattern in settings.get("tool", {}).get("uv", {}).get("workspace", {}).get("members", []):
        yield from folder.glob(pattern)


@functools.cache
def _roots(folder: pathlib.Path) -> tuple[pathlib.Path, ...]:
    """Where a file in a folder can import from: its project, the workspace's other packages, their virtual environment,
    and the standard library.
    """
    found: list[pathlib.Path] = []
    for parent in (folder, *folder.parents):
        for package in (parent, *_members(parent)):
            found += [package, package / "src"]

        found += parent.glob(".venv/lib/python*/site-packages")
        if ".git" in _entries(parent):
            break

    return (*found, pathlib.Path(sysconfig.get_path("stdlib")))


def _is_module(module: str, name: str, folder: pathlib.Path) -> bool:
    """True when a from-import takes a module, not a name inside one."""
    level = len(module) - len(module.lstrip("."))
    parts = [part for part in module.lstrip(".").split(".") if part]
    roots = (folder, *folder.parents)[level - 1 : level] if level else _roots(folder)
    wanted = {name, f"{name}.py", f"{name}.pyi"}
    return any(wanted & _entries(root.joinpath(*parts)) for root in roots)


def _prefix(origin: str, folder: pathlib.Path) -> str:
    """The module to show before a name, or nothing when the style guide lets the name stand alone."""
    module, _, name = origin.partition(":")
    if module in _EXEMPT:
        return ""

    last = module.rsplit(".", 1)[-1]
    if name in (last, last.removesuffix("s"), last.removesuffix("es")) or _is_module(module, name, folder):
        return ""

    level = len(module) - len(module.lstrip("."))
    return last or (folder, *folder.parents)[level - 1].name


def _is_ambiguous(module: str, meanings: dict[str, set[str]], modules: set[str]) -> bool:
    """True when a module's last part also names something else: a variable, another module, or one of Python's own."""
    last = module.rsplit(".", 1)[-1]
    others = meanings.get(last, set()) | {other for other in modules if other.rsplit(".", 1)[-1] == last}
    return bool(others - {module}) or (last in sys.stdlib_module_names and last != module)


def _gaps(tree: ast.Module, lines: list[str]) -> list[int]:
    """The lines, from 0, that end a block and have no blank line before the next statement."""
    found = set()
    for node in ast.walk(tree):
        for name in ("body", "orelse", "finalbody"):
            statements = getattr(node, name, None)
            if not isinstance(statements, list):
                continue

            for block, following in zip(statements, statements[1:], strict=False):
                if not hasattr(block, "body") and not isinstance(block, ast.Match):
                    continue

                decorators = getattr(following, "decorator_list", [])
                first = min([following.lineno, *(decorator.lineno for decorator in decorators)]) - 1
                between = lines[block.end_lineno : first]
                if first < block.end_lineno or any(not line.strip() for line in between):
                    continue

                inside = 0
                for line in between:
                    if len(line) - len(line.lstrip()) <= block.col_offset:
                        break

                    inside += 1

                found.add(block.end_lineno - 1 + inside)

    return sorted(found)


def _comments(text: str) -> tuple[list[dict[str, int]], list[types.FoldingRange]]:
    """The comments to dim, and a fold for each run of them that has two or more lines to itself."""
    found: list[dict[str, int]] = []
    runs: list[tuple[int, int, int]] = []
    for token in tokenize.generate_tokens(io.StringIO(text).readline):
        if token.type != tokenize.COMMENT or _DIRECTIVE.match(token.string):
            continue

        row, column = token.start
        before = token.line[:column]
        start = len(before.encode())
        found.append({"row": row - 1, "column": start, "end_row": row - 1, "end_column": start + len(token.string.encode())})
        if before.strip():
            continue

        if runs and runs[-1][1:] == (row - 2, column):
            runs[-1] = (runs[-1][0], row - 1, column)
        else:
            runs.append((row - 1, row - 1, column))

    return found, [types.FoldingRange(first, last) for first, last, _ in runs if last > first]


def _is_docstring(node: ast.AST | None) -> bool:
    """True for a string that stands alone, which documents what it's in or what it follows."""
    return isinstance(node, ast.Expr) and isinstance(node.value, ast.Constant) and isinstance(node.value.value, str)


def _docstrings(tree: ast.Module, lines: list[str]) -> tuple[list[dict[str, int]], list[types.FoldingRange]]:
    """The docstrings to dim, and a fold for each that spans lines. One that opens with bare quotes folds from its first words."""
    found: list[dict[str, int]] = []
    folds: list[types.FoldingRange] = []
    for node in ast.walk(tree):
        if not isinstance(node, ast.Expr) or not _is_docstring(node):
            continue

        (row, column), (end_row, end_column) = _start(node), _end(node)
        found.append({"row": row, "column": column, "end_row": end_row, "end_column": end_column})
        first = row
        while first < end_row and not lines[first].strip().lstrip("rRuU").strip("\"'\\"):
            first += 1

        if first < end_row:
            folds.append(types.FoldingRange(first, end_row))

    return found, folds


def _folds(tree: ast.Module) -> list[types.FoldingRange]:
    """A fold for each run of imports, and for everything else that spans lines. No fold has a kind, since editors close some by kind."""
    found: set[tuple[int, int]] = set()
    for is_import, group in itertools.groupby(tree.body, lambda node: isinstance(node, (ast.Import, ast.ImportFrom))):
        statements = list(group)
        if is_import:
            found.add((statements[0].lineno - 1, _end(statements[-1])[0]))

    foldable = (ast.Call, ast.List, ast.Dict, ast.Set, ast.Tuple, ast.Constant, *_COMPREHENSIONS)
    documentation = {node.value for node in ast.walk(tree) if isinstance(node, ast.Expr) and _is_docstring(node)}
    for node in ast.walk(tree):
        if node in documentation:
            continue

        if isinstance(node, foldable) or (isinstance(node, ast.stmt) and (hasattr(node, "body") or isinstance(node, ast.Match))):
            found.add((node.lineno - 1, _end(node)[0]))

    return [types.FoldingRange(first, last) for first, last in sorted(found) if last > first]


class _File:
    """Everything known about one version of a file."""

    def __init__(self, text: str, folder: pathlib.Path) -> None:
        text, tree = _parsed(text)
        names = _Names(tree)
        self.folder = folder
        self.gaps = _gaps(tree, text.split("\n"))
        comments, runs = _comments(text)
        docstrings, docstring_folds = _docstrings(tree, text.split("\n"))
        self.dimmed = comments + docstrings
        runs += docstring_folds
        self.folds = _folds(tree) + runs
        self.closed = sorted(run.start_line for run in runs)
        self.parameters = names.parameters
        self.prefixes: list[tuple[_Position, str]] = []
        self._at: list[tuple[_Position, _Binding, str]] = []
        modules = {origin.partition(":")[0] for origin in names.origins}
        for use in names.uses:
            binding = _binding(use)
            if binding is None:
                continue

            start = _start(use.node)
            origins = {other.origin for other in _bindings(use)}
            if binding.origin and len(origins) == 1 and (prefix := _prefix(binding.origin, folder)):
                module = binding.origin.partition(":")[0]
                if not module.startswith(".") and _is_ambiguous(module, names.meanings, modules):
                    prefix = ".".join(module.split(".")[-2:])

                self.prefixes.append((start, prefix))

            self._at.append((start, binding, use.scope.label))
            always = use.path == binding.path[: len(use.path)]
            _describe(use, binding.shape, always, names.parents)

        scopes = [names.module, *{id(use.scope): use.scope for use in names.uses}.values()]
        for scope in scopes:
            for binding in (binding for group in scope.bindings.values() for binding in group if binding.is_variable):
                self._at.append((binding.start, binding, scope.label))

    def hints(self) -> list[types.InlayHint]:
        """The inlay hints."""
        prefixes = [_hint(position, f"{prefix}.") for position, prefix in self.prefixes]
        shapes = [
            _hint(parameter.after, f"{parameter.separator}{_shortened(parameter.binding.shape)}")
            for parameter in self.parameters
            if parameter.binding.shape.members
        ]
        return prefixes + shapes

    def hover(self, position: _Position) -> str:
        """What there is to say about the name at a position, as Markdown."""
        row, column = position
        for (line, start), binding, label in self._at:
            if line != row or not start <= column < start + len(binding.name.encode()):
                continue

            if binding.origin:
                module, _, name = binding.origin.partition(":")
                return f"`{name}` from `{module}`"

            details = "\n".join(_details(binding.shape)) if binding.is_variable else ""
            return f"What {label} uses on `{binding.name}`:\n\n{details}" if details else ""

        return ""


def _hint(position: _Position, label: str) -> types.InlayHint:
    return types.InlayHint(types.Position(*position), label)


def _parsed(text: str) -> tuple[str, ast.Module]:
    """A file's syntax. While a line is half typed, that line counts as pass, so the rest keeps its styling."""
    lines = text.split("\n")
    for _ in range(_REPAIRS):
        try:
            return "\n".join(lines), ast.parse("\n".join(lines))
        except SyntaxError as error:
            row = min(error.lineno or 1, len(lines)) - 1
            line = lines[row]
            lines[row] = line[: len(line) - len(line.lstrip())] + "pass"

    return "\n".join(lines), ast.parse("\n".join(lines))


_server = lsp.LanguageServer("python-style", "1")
_files: dict[str, _File] = {}


def _file(uri: str) -> _File:
    """A file's analysis. Without one, the editor is told to keep what it already shows."""
    if uri not in _files:
        raise exceptions.JsonRpcContentModified("the file doesn't parse yet")

    return _files[uri]


@_server.feature(types.TEXT_DOCUMENT_DID_OPEN)
@_server.feature(types.TEXT_DOCUMENT_DID_CHANGE)
def _changed(server: lsp.LanguageServer, params: types.DidOpenTextDocumentParams | types.DidChangeTextDocumentParams) -> None:
    uri = params.text_document.uri
    document = server.workspace.get_text_document(uri)
    _files.pop(uri, None)
    try:
        file = _File(document.source, pathlib.Path(document.path).parent)
    except (SyntaxError, ValueError, RecursionError, tokenize.TokenError):
        return

    _files[uri] = file
    decorations = {"uri": uri, "version": document.version, "gaps": file.gaps, "dimmed": file.dimmed, "folds": file.closed}
    server.protocol.notify("python/decorations", decorations)


@_server.feature(types.TEXT_DOCUMENT_DID_CLOSE)
def _closed(params: types.DidCloseTextDocumentParams) -> None:
    _files.pop(params.text_document.uri, None)


@_server.feature(types.TEXT_DOCUMENT_INLAY_HINT)
def _inlay_hints(params: types.InlayHintParams) -> list[types.InlayHint]:
    return _file(params.text_document.uri).hints()


@_server.feature(types.TEXT_DOCUMENT_FOLDING_RANGE)
def _folding_ranges(params: types.FoldingRangeParams) -> list[types.FoldingRange]:
    return _file(params.text_document.uri).folds


@_server.feature(types.TEXT_DOCUMENT_HOVER)
def _hover(params: types.HoverParams) -> types.Hover | None:
    position = params.position
    text = _file(params.text_document.uri).hover((position.line, position.character))
    return types.Hover(types.MarkupContent(types.MarkupKind.Markdown, text)) if text else None


if __name__ == "__main__":
    _server.start_io()
