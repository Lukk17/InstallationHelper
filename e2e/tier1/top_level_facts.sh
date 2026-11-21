#!/usr/bin/env bash
#
# Tier 1: the playbook reads a fact only through ansible_facts, never as a top-level ansible_<fact>
# variable, and it still works when ansible-core stops injecting the facts as variables.
#
# ansible-core 2.20 and later print `[DEPRECATION WARNING]: INJECT_FACTS_AS_VARS default to `True` is
# deprecated` for every top-level fact a run reads, and the 2.21.5 source of ansible/vars/manager.py
# names 2.24 as the release that turns the setting off. From then on ansible_env, ansible_user_id,
# ansible_distribution and every other top-level fact is undefined, and a task that reads one stops the
# play. GitHub runs 44334164246 and 44334171501 printed the warning for group_vars/all.yaml:199:16,
# non_root_user, and sixteen more reads sat in four roles, docs/regression_ledger.md 10.379.
#
# Two halves.
#
# The static half reads every YAML file and template under setup/ansible/, e2e/tier1/ and e2e/tier3/ the
# way YAML does, parses every Jinja expression in them with Jinja's own parser, the text inside {{ }} and
# {% %} and the whole of a when, changed_when, failed_when, until, that or var, and fails a variable
# whose name starts with ansible_ and is not a magic variable, a connection variable, ansible_facts or
# one of the two variables a rescue gets. It fails the same name read through hostvars or vars, through
# lookup('vars'), or as a key of ansible_facts, where the facts carry no prefix, and a set_fact, vars,
# register or loop_var that defines a variable under such a name. The fixtures that hand facts to a
# lifted task, the Python under e2e/lib/ and the scripts under e2e/tier1/, fail a dictionary key or an
# extra variable under such a name, because a fixture that feeds ansible_architecture hides a task that
# reads it. The allowed names are the magic variables and connection variables of the special
# variables page of the Ansible documentation, read on 2026-11-21, every name in MAGIC_VARIABLE_MAPPING
# of the installed ansible-core, and ansible_failed_task and ansible_failed_result, which the strategy
# plugin sets for a rescue. Before it reads the repository it runs its reader against planted files and
# requires it to name exactly the planted reads, and it fails when it reads fewer files or fewer reads
# of ansible_facts than it was written against. It also reads OS_VARIABLES and OS_FACT_KEYS out of
# setup/ansible/callback_plugins/dual_logger.py, the names the callback hides a skip as "not for this
# OS" by, and fails a name no when condition of the playbook reads, a variable that
# setup/ansible/tasks/derive_os_facts.yaml does not set, a variable that file sets and a condition
# reads which OS_VARIABLES lacks, and an ansible_facts key a condition reads which OS_FACT_KEYS lacks,
# because ansible_system and os_family stayed in the old pattern long after the conditions stopped
# reading them and ih_family never reached it, docs/regression_ledger.md 10.384 and 10.385.
#
# A fact a task gets back from its module carries no ansible_ prefix at all. getent returns
# getent_<database>, the dnf action pkg_mgr, and with the facts not injected each exists only as
# ansible_facts['getent_group'] and so on, while set_fact and include_vars hand back variables, which
# the strategy of ansible-core 2.21.5 stores as variables. GitHub run 44888888366 stopped on Debian,
# Ubuntu, Pop!_OS, Arch and CachyOS with "'getent_group' is undefined", docs/regression_ledger.md
# 10.389. So the static half resolves the module of every task with the plugin loader of the installed
# ansible-core and takes the names of the facts it returns from the module's own RETURN documentation
# under ansible_facts and from every dictionary of constant keys the module or its action plugin hands
# back as ansible_facts, a <database> in a name standing for that argument of the task. It fails such a
# name read as a variable of its own, through hostvars, through vars or through lookup('vars'), and it
# runs its reader against a planted task file first and requires it to name exactly the planted reads.
#
# The runtime half runs ansible-playbook on this machine's own facts with the facts not injected,
# which e2e/lib/common.sh sets for every check, so every lifted task any check runs reads them the way
# a future ansible-core will. It first proves the setting is in force, ansible_env undefined and
# ansible_facts['env'] defined, then proves that setup/ansible/ansible.cfg alone, with the variable of
# common.sh taken away, keeps the facts from being injected too, because every run setup.sh starts reads
# that file and no other. Then it renders non_root_user out of the shipped group_vars/all.yaml, then
# requires every key the playbook reads through ansible_facts to be one this machine's facts carry, and
# every top-level ansible_<fact> name the static half found to resolve, which it cannot. A key a
# getent task returns is no gathered fact, so a third play derives the OS names and loads os_dict
# through the shipped tasks, runs every getent task of setup/ansible/ and e2e/tier3/ as written without
# its when and become, requires each fact it returned to be in ansible_facts and no variable of its
# own, and renders every expression of those folders that reads such a fact, which must render.

source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

require_cmd ansible-playbook
require_python "the playbook reads facts only through ansible_facts" "top-level facts"

LABEL="top-level facts"
SELF="${BASH_SOURCE[0]##*/}"

info "Tier 1: the playbook reads facts only through ansible_facts and runs with the facts not injected"

work_dir="$(mktemp -d)"
cleanup() { rm -rf -- "${work_dir}"; }
trap cleanup EXIT

report_status=0
report="$(ANSIBLE_DEPRECATION_WARNINGS=False "${PYTHON}" - "${REPO_ROOT}" "${SELF}" "${work_dir}/reads.json" <<'PYEOF'
import ast
import json
import pathlib
import re
import sys

import jinja2
import jinja2.nodes as nodes
import yaml

REPO = pathlib.Path(sys.argv[1])
SELF = sys.argv[2]
READS_OUT = pathlib.Path(sys.argv[3])

try:
    from ansible import constants as ansible_constants
    MAPPED = {name for names in getattr(ansible_constants, 'MAGIC_VARIABLE_MAPPING', {}).values() for name in names}
except ImportError:
    MAPPED = set()
if not MAPPED:
    print('FAIL MAGIC_VARIABLE_MAPPING of the installed ansible-core named no connection variable, so the '
          'allowed names cannot be read')
    sys.exit(0)
try:
    from ansible.playbook.task import Task
    from ansible.plugins.loader import action_loader, init_plugin_loader, module_loader
    init_plugin_loader()
    TASK_KEYWORDS = set(getattr(Task, 'fattributes', None) or ())
except ImportError:
    TASK_KEYWORDS = set()
if 'when' not in TASK_KEYWORDS:
    print('FAIL the task keywords and the plugin loader of the installed ansible-core could not be read, so no '
          'module of a task can be told apart from its keywords')
    sys.exit(0)
TASK_KEYWORDS |= {'block', 'rescue', 'always', 'local_action'}

DOCUMENTED = {
    'ansible_check_mode', 'ansible_collection_name', 'ansible_config_file', 'ansible_dependent_role_names',
    'ansible_diff_mode', 'ansible_forks', 'ansible_index_var', 'ansible_inventory_sources', 'ansible_limit',
    'ansible_loop', 'ansible_loop_var', 'ansible_parent_role_names', 'ansible_parent_role_paths',
    'ansible_play_batch', 'ansible_play_hosts', 'ansible_play_hosts_all', 'ansible_play_name',
    'ansible_play_role_names', 'ansible_playbook_python', 'ansible_role_name', 'ansible_role_names',
    'ansible_run_tags', 'ansible_search_path', 'ansible_skip_tags', 'ansible_verbosity', 'ansible_version',
    'ansible_become_user', 'ansible_connection', 'ansible_host', 'ansible_python_interpreter', 'ansible_user',
}
RESCUE = {'ansible_failed_task', 'ansible_failed_result'}
ALLOWED = DOCUMENTED | MAPPED | RESCUE | {'ansible_facts'}

BARE = {'when', 'changed_when', 'failed_when', 'until', 'that', 'var'}
SET_FACT = {'set_fact', 'ansible.builtin.set_fact', 'ansible.legacy.set_fact'}
VARIABLE_FILE = re.compile(r'(^|/)(group_vars|host_vars|defaults|vars)/')
EXPRESSION = re.compile(r'\{\{.*?\}\}', re.S)
FIXTURE_KEY = re.compile(r'''(["'])(ansible_[a-z0-9_]+)\1\s*:''')
FIXTURE_EXTRA = re.compile(r'''(?:-e|--extra-vars)[\s=]+["']?(ansible_[a-z0-9_]+)=''')
ENVIRONMENT = jinja2.Environment(extensions=['jinja2.ext.do', 'jinja2.ext.loopcontrols'])
MODULE_KEY = re.compile(r'[a-z0-9_]+(\.[a-z0-9_]+)*')
PLACEHOLDER = re.compile(r'<([a-z_]+)>')
RETURN_DOC = re.compile(r'^RETURN\s*=\s*r?("""|\'\'\')(.*?)\1', re.S | re.M)
SHIPPED = ('setup/ansible/', 'e2e/tier3/')
LIFTED_MODULES = {'ansible.builtin.getent'}
RETURNED_CACHE = {}


class TaskLoader(yaml.SafeLoader):
    pass


TaskLoader.add_multi_constructor(
    '!', lambda loader, suffix, node: loader.construct_scalar(node) if isinstance(node, yaml.ScalarNode) else None)


def is_fact_name(name):
    return name.startswith('ansible_') and name not in ALLOWED


def plugin_source(loader, key):
    context = loader.find_plugin_with_context(key)
    if not context.resolved or not context.plugin_resolved_path:
        return None, ''
    return context.resolved_fqcn, pathlib.Path(context.plugin_resolved_path).read_text(encoding='utf-8', errors='replace')


def literal_fact_keys(source):
    """The constant keys of every dictionary a plugin hands back as ansible_facts."""
    try:
        tree = ast.parse(source)
    except SyntaxError:
        return set()
    found = set()
    for node in ast.walk(tree):
        value = None
        if isinstance(node, ast.Assign) and any(
                isinstance(target, ast.Subscript) and isinstance(target.slice, ast.Constant)
                and target.slice.value == 'ansible_facts' for target in node.targets):
            value = node.value
        elif isinstance(node, ast.keyword) and node.arg == 'ansible_facts':
            value = node.value
        if isinstance(value, ast.Dict):
            found.update(key.value for key in value.keys if isinstance(key, ast.Constant) and isinstance(key.value, str))
    return found


def returned_fact_names(key):
    """(fully qualified name, names of the facts it returns) of the module a task key names, or None."""
    if key not in RETURNED_CACHE:
        fqcn, module_source = plugin_source(module_loader, key)
        answer = None
        if fqcn:
            names = literal_fact_keys(module_source) | literal_fact_keys(plugin_source(action_loader, key)[1])
            match = RETURN_DOC.search(module_source)
            try:
                documented = yaml.safe_load(match.group(2)) if match else None
            except yaml.YAMLError:
                documented = None
            facts = documented.get('ansible_facts') if isinstance(documented, dict) else None
            if isinstance(facts, dict) and isinstance(facts.get('contains'), dict):
                names.update(facts['contains'])
            answer = (fqcn, {name for name in names if not name.startswith('ansible_')})
        RETURNED_CACHE[key] = answer
    return RETURNED_CACHE[key]


def returning_tasks(rel, text):
    """Every task of one task file whose module returns facts, one entry per fact name it returns."""
    found = []

    def task_entries(task):
        for key, arguments in task.items():
            if not isinstance(key, str) or key in TASK_KEYWORDS or key.startswith('with_') \
                    or not MODULE_KEY.fullmatch(key):
                continue
            answer = returned_fact_names(key)
            if not answer:
                continue
            for name in sorted(answer[1]):
                def argument(match):
                    value = arguments.get(match.group(1)) if isinstance(arguments, dict) else None
                    if isinstance(value, str) and '{{' not in value and '{%' not in value:
                        return re.escape(value)
                    return '[A-Za-z0-9_]+'
                pattern = PLACEHOLDER.sub(argument, re.escape(name))
                literal = None if '[A-Za-z0-9_]+' in pattern else re.sub(r'\\(.)', r'\1', pattern)
                found.append({'file': rel, 'name': str(task.get('name', '')), 'fqcn': answer[0], 'module': key,
                              'fact': name, 'pattern': pattern, 'literal': literal, 'task': task})

    def walk(node):
        if isinstance(node, list):
            for item in node:
                if isinstance(item, dict):
                    task_entries(item)
                walk(item)
        elif isinstance(node, dict):
            for value in node.values():
                walk(value)

    if VARIABLE_FILE.search(rel):
        return found
    try:
        for document in yaml.load_all(text, Loader=TaskLoader):
            walk(document)
    except yaml.YAMLError:
        pass
    return found


def returned_fact(name, returned):
    return next((entry for entry in returned if re.fullmatch(entry['pattern'], name)), None)


def returned_reads(tree, returned):
    """(names read as variables, keys read through ansible_facts, other wrong reads) of returned facts."""
    top, keys, other = [], [], []
    for node in tree.find_all(nodes.Name):
        entry = returned_fact(node.name, returned)
        if entry and node.ctx == 'load':
            top.append((node.name, entry))
    for node in tree.find_all((nodes.Getitem, nodes.Getattr)):
        key = const_text(node.arg) if isinstance(node, nodes.Getitem) else node.attr
        entry = returned_fact(key, returned) if key is not None else None
        if not entry:
            continue
        base = node.node
        if isinstance(base, nodes.Name) and base.name == 'ansible_facts':
            keys.append(key)
        elif isinstance(base, nodes.Getitem) and isinstance(base.node, nodes.Name) and base.node.name == 'hostvars':
            other.append('%s read through hostvars, a fact the %s task "%s" returns, where ansible_facts[%r] is meant'
                         % (key, entry['fqcn'], entry['name'], key))
        elif isinstance(base, nodes.Name) and base.name == 'vars':
            other.append('%s read through vars, a fact the %s task "%s" returns, where ansible_facts[%r] is meant'
                         % (key, entry['fqcn'], entry['name'], key))
    for node in tree.find_all(nodes.Call):
        if isinstance(node.node, nodes.Name) and node.node.name in ('lookup', 'query', 'q'):
            arguments = [const_text(a) for a in node.args]
            if arguments and arguments[0] in ('vars', 'ansible.builtin.vars'):
                other += ["%s read through lookup('vars'), a fact a task returns, where ansible_facts[%r] is meant"
                          % (a, a) for a in arguments[1:] if a and returned_fact(a, returned)]
    return top, keys, other


def const_text(node):
    return node.value if isinstance(node, nodes.Const) and isinstance(node.value, str) else None


def expression_reads(tree):
    """(top-level fact names, keys read through ansible_facts, other wrong reads) of one parsed template."""
    top, keys, other = [], [], []
    for node in tree.find_all(nodes.Name):
        if is_fact_name(node.name):
            top.append(node.name)
    for node in tree.find_all((nodes.Getitem, nodes.Getattr)):
        key = const_text(node.arg) if isinstance(node, nodes.Getitem) else node.attr
        base = node.node
        if isinstance(base, nodes.Name) and base.name == 'ansible_facts':
            if key is None:
                continue
            if key.startswith('ansible_'):
                other.append("ansible_facts key '%s', where the facts carry no ansible_ prefix" % key)
            else:
                keys.append(key)
            continue
        if key is None or not is_fact_name(key):
            continue
        through_hostvars = isinstance(base, nodes.Getitem) and isinstance(base.node, nodes.Name) \
            and base.node.name == 'hostvars'
        through_vars = isinstance(base, nodes.Name) and base.name == 'vars'
        if through_hostvars or through_vars:
            other.append('%s read through %s' % (key, 'hostvars' if through_hostvars else 'vars'))
    for node in tree.find_all(nodes.Call):
        if isinstance(node.node, nodes.Name) and node.node.name in ('lookup', 'query', 'q'):
            arguments = [const_text(a) for a in node.args]
            if arguments and arguments[0] in ('vars', 'ansible.builtin.vars'):
                other += ["%s read through lookup('vars')" % a for a in arguments[1:] if a and is_fact_name(a)]
    return top, keys, other


def scalars(node, key=None, parent=None):
    """(scalar node, its key, the key of the mapping holding it) for every scalar of a YAML node."""
    if isinstance(node, yaml.ScalarNode):
        yield node, key, parent
    elif isinstance(node, yaml.SequenceNode):
        for item in node.value:
            yield from scalars(item, key, parent)
    elif isinstance(node, yaml.MappingNode):
        for key_node, value_node in node.value:
            name = key_node.value if isinstance(key_node, yaml.ScalarNode) else None
            yield key_node, '<key>', key
            yield from scalars(value_node, name, key)


def read_yaml(rel, text, sink):
    for document in yaml.compose_all(text, Loader=yaml.SafeLoader):
        if document is None:
            continue
        if VARIABLE_FILE.search(rel) and isinstance(document, yaml.MappingNode):
            for key_node, _ in document.value:
                if isinstance(key_node, yaml.ScalarNode) and is_fact_name(key_node.value):
                    sink['problems'].append('%s:%d defines a variable named %s, the name of a fact'
                                            % (rel, key_node.start_mark.line + 1, key_node.value))
        for node, key, parent in scalars(document):
            line = node.start_mark.line + 1
            if node.tag != 'tag:yaml.org,2002:str':
                continue
            value = node.value
            if key == 'when':
                sink['conditions'].append((rel, ' '.join(value.split())))
            if key == '<key>':
                if (parent in SET_FACT or parent == 'vars') and is_fact_name(value):
                    sink['problems'].append('%s:%d defines a variable named %s, the name of a fact' % (rel, line, value))
                continue
            if key in ('register', 'loop_var') and is_fact_name(value.strip()):
                sink['problems'].append('%s:%d defines a variable named %s, the name of a fact'
                                        % (rel, line, value.strip()))
                continue
            if key in BARE and '{{' not in value and '{%' not in value:
                source = '{{ ' + value + ' }}'
            elif '{{' in value or '{%' in value or '{#' in value:
                source = value
            else:
                continue
            read_template(rel, line, source, sink, strict=key != 'var')


def read_template(rel, line, source, sink, strict, render=True):
    try:
        tree = ENVIRONMENT.parse(source)
    except jinja2.TemplateSyntaxError as error:
        if strict:
            sink['problems'].append('%s:%d does not parse as Jinja, so nothing in it was read: %s' % (rel, line, error))
        return
    sink['expressions'] += 1
    top, keys, other = expression_reads(tree)
    for name in top:
        sink['problems'].append('%s:%d reads %s, a top-level fact, where ansible_facts[%r] is meant'
                                % (rel, line, name, name[len('ansible_'):]))
        sink['top'].add(name)
    for text in other:
        sink['problems'].append('%s:%d reads %s' % (rel, line, text))
    sink['keys'].update(keys)
    sink['fact_reads'] += len(keys)
    returned_top, returned_keys, returned_other = returned_reads(tree, sink['returned'])
    for name, entry in returned_top:
        sink['problems'].append('%s:%d reads %s, a fact the %s task "%s" of %s returns, which is no variable of '
                                'its own once facts are not injected, where ansible_facts[%r] is meant'
                                % (rel, line, name, entry['fqcn'], entry['name'], entry['file'], name))
    for text in returned_other:
        sink['problems'].append('%s:%d reads %s' % (rel, line, text))
    sink['returned_keys'].update(returned_keys)
    if render and rel.startswith(SHIPPED) and (returned_top or returned_keys or returned_other):
        sink['returned_reads'].append({'loc': '%s:%d' % (rel, line), 'source': source})


def read_fixture(rel, text, sink):
    for pattern in (FIXTURE_KEY, FIXTURE_EXTRA):
        for match in pattern.finditer(text):
            name = match.group(match.lastindex)
            if is_fact_name(name):
                sink['problems'].append('%s:%d hands a lifted task a variable named %s, the name of a fact, which '
                                        'no ansible-core defines once facts are not injected'
                                        % (rel, text.count('\n', 0, match.start()) + 1, name))
    for match in EXPRESSION.finditer(text):
        read_template(rel, text.count('\n', 0, match.start()) + 1, match.group(), sink, strict=False, render=False)


def new_sink(returned=()):
    unique = {}
    for entry in returned:
        unique.setdefault(entry['pattern'], entry)
    return {'problems': [], 'top': set(), 'keys': set(), 'expressions': 0, 'fact_reads': 0, 'conditions': [],
            'returned': list(unique.values()), 'returned_keys': set(), 'returned_reads': []}


PLANTED_YAML = r"""
- name: every way a task reads a top-level fact
  ansible.builtin.set_fact:
    one: "{{ ansible_env.HOME }}"
    two: >-
      {{ ansible_facts['env'].HOME | default(ansible_user_id) }}
    three: "{{ hostvars[inventory_hostname]['ansible_distribution'] }}"
    four: "{{ lookup('ansible.builtin.vars', 'ansible_os_family') }}"
    five: "{{ ansible_facts.ansible_architecture }}"
    ansible_kernel: "{{ ansible_facts['kernel'] }}"
    sound_one: "{{ ansible_facts['env'].HOME }} {{ ansible_check_mode }} {{ job.ansible_job_id }}"
    sound_two: plain text naming ansible_env outside Jinja
    sound_three: !unsafe "{{ ansible_env }}"
    sound_four: "{% raw %}{{ ansible_env }}{% endraw %}"
    sound_five: "{{ ansible_play_hosts | length }} {{ ansible_loop.index | default(0) }} {{ ansible_become_user }}"
  when: ansible_system == 'Linux'
  register: ansible_hostname
- name: a rescue reads what the strategy sets
  ansible.builtin.debug:
    msg: "{{ ansible_failed_task.name }} {{ ansible_failed_result.msg | default('') }}"
  when:
    - ansible_facts['system'] == 'Linux'
"""
PLANTED_TEMPLATE = "{# ansible_env #}{{ ansible_date_time.iso8601 }} {{ ansible_facts['date_time'].iso8601 }}\n"
PLANTED_FIXTURE = """
'vars': {'ansible_facts': {'system': 'Linux'}, 'ansible_distribution': 'Debian', 'ansible_become': False},
ansible-playbook -e ansible_become=false -e ansible_machine=x86_64 play.yaml
ansible_python="$(command -v python3)"
docker ps --format '{{.Names}}'
"""
planted = new_sink()
read_yaml('planted.yaml', PLANTED_YAML, planted)
read_template('planted.j2', 1, PLANTED_TEMPLATE, planted, strict=True)
read_fixture('planted.sh', PLANTED_FIXTURE, planted)
wanted = ['reads ansible_env,', 'reads ansible_user_id,', 'ansible_distribution read through hostvars',
          'ansible_os_family read through lookup', "ansible_facts key 'ansible_architecture'",
          'defines a variable named ansible_kernel', 'reads ansible_system,', 'defines a variable named ansible_hostname',
          'reads ansible_date_time,', 'variable named ansible_distribution', 'variable named ansible_machine']
named = [next((p for p in planted['problems'] if w in p), None) for w in wanted]
if len(planted['problems']) != len(wanted) or None in named:
    print('FAIL the reader, run against planted files, named %d reads where it must name exactly the %d planted ones: %s'
          % (len(planted['problems']), len(wanted), ' | '.join(planted['problems']) or 'none'))
    sys.exit(0)
planted_conditions = [text for _, text in planted['conditions']]
if planted_conditions != ["ansible_system == 'Linux'", "ansible_facts['system'] == 'Linux'"]:
    print('CALLBACK_FAIL the reader, run against planted files, collected the when conditions %r where it must '
          'collect the one written as a string and the one written as a list' % planted_conditions)
    sys.exit(0)

PLANTED_RETURNING = r"""
- name: planted group lookup
  ansible.builtin.getent:
    database: group
    key: root
- name: planted lookup of a database a variable names
  getent:
    database: "{{ planted_database }}"
- name: planted install, whose action reports the package manager
  ansible.builtin.dnf:
    name: planted
- name: planted variable, which set_fact keeps a variable
  ansible.builtin.set_fact:
    planted_variable: true
- name: planted reads
  ansible.builtin.debug:
    msg: >-
      {{ getent_group.root }} {{ ansible_facts['getent_group'].root }} {{ planted_variable }}
      {{ hostvars[inventory_hostname]['getent_shadow'] }} {{ ansible_facts.getent_passwd }}
  when: pkg_mgr == 'dnf'
"""
planted_returning = returning_tasks('e2e/tier3/planted_returning.yaml', PLANTED_RETURNING)
planted_facts = sorted((entry['fqcn'], entry['fact'], entry['literal'] or entry['pattern']) for entry in planted_returning)
wanted_facts = [('ansible.builtin.dnf', 'pkg_mgr', 'pkg_mgr'), ('ansible.builtin.getent', 'getent_<database>', 'getent_[A-Za-z0-9_]+'),
                ('ansible.builtin.getent', 'getent_<database>', 'getent_group')]
if planted_facts != wanted_facts:
    print('FAIL the reader, run against a planted task file, found the returned facts %r where it must find exactly %r, '
          'and none for set_fact' % (planted_facts, wanted_facts))
    sys.exit(0)
planted = new_sink(planted_returning)
read_yaml('e2e/tier3/planted_returning.yaml', PLANTED_RETURNING, planted)
wanted = ['reads getent_group, a fact the ansible.builtin.getent task', 'getent_shadow read through hostvars',
          'reads pkg_mgr, a fact the ansible.builtin.dnf task']
named = [next((p for p in planted['problems'] if w in p), None) for w in wanted]
if len(planted['problems']) != len(wanted) or None in named or planted['returned_keys'] != {'getent_group', 'getent_passwd'} \
        or len(planted['returned_reads']) != 2:
    print('FAIL the reader, run against a planted task file, named %d reads of a returned fact where it must name exactly '
          'the %d planted ones, found the keys %s through ansible_facts where it must find getent_group and getent_passwd, '
          'and kept %d reads to render where it must keep 2: %s'
          % (len(planted['problems']), len(wanted), sorted(planted['returned_keys']), len(planted['returned_reads']),
             ' | '.join(planted['problems']) or 'none'))
    sys.exit(0)

files = 0
texts = []
roots = [REPO / 'setup' / 'ansible', REPO / 'e2e' / 'tier1', REPO / 'e2e' / 'tier3']
for root in roots:
    for path in sorted(root.rglob('*')):
        if path.is_file() and path.suffix in ('.yaml', '.yml', '.j2'):
            texts.append((path, path.relative_to(REPO).as_posix(), path.read_text(encoding='utf-8')))
returning = [entry for path, rel, text in texts if path.suffix != '.j2' for entry in returning_tasks(rel, text)]
sink = new_sink(returning)
for path, rel, text in texts:
    files += 1
    if path.suffix == '.j2':
        read_template(rel, 1, text, sink, strict=True)
        continue
    try:
        read_yaml(rel, text, sink)
    except yaml.YAMLError as error:
        sink['problems'].append('%s does not parse as YAML: %s' % (rel, error))

lifted = [entry for entry in returning if entry['fqcn'] in LIFTED_MODULES and entry['file'].startswith(SHIPPED)]
shipped_keys = {key for key in sink['keys'] if not returned_fact(key, lifted)}
shipped_reads = sink['fact_reads']
fixtures = sorted((REPO / 'e2e' / 'lib').glob('*.py')) + sorted((REPO / 'e2e' / 'tier1').rglob('*.sh')) \
    + sorted((REPO / 'e2e' / 'tier1').rglob('*.py'))
for path in fixtures:
    if path.name == SELF:
        continue
    files += 1
    read_fixture(path.relative_to(REPO).as_posix(), path.read_text(encoding='utf-8'), sink)

if files < 100 or shipped_reads < 100 or len(lifted) < 2 or len(sink['returned_reads']) < 2:
    print('FAIL the reader read %d files, %d reads of ansible_facts, %d getent tasks under %s and %d reads of the facts '
          'they return, fewer than it was written against, so nothing is proven'
          % (files, shipped_reads, len(lifted), ' and '.join(SHIPPED), len(sink['returned_reads'])))
    sys.exit(0)
for problem in sink['problems']:
    print('FAIL %s' % problem)
if not sink['problems']:
    print('OK the %d Jinja expressions of the %d files read name no top-level fact and no fact a task returns, read '
          '%d facts through ansible_facts, %d of them facts the %d tasks whose module returns facts get back, and the '
          'reader named the planted reads' % (sink['expressions'], files, shipped_reads, len(sink['returned_keys']),
                                              len({id(entry['task']) for entry in returning})))

CALLBACK = 'setup/ansible/callback_plugins/dual_logger.py'
DERIVATION = 'setup/ansible/tasks/derive_os_facts.yaml'
declared = {}
for node in ast.walk(ast.parse((REPO / CALLBACK).read_text(encoding='utf-8'))):
    if isinstance(node, ast.Assign) and len(node.targets) == 1 and isinstance(node.targets[0], ast.Name) \
            and node.targets[0].id in ('OS_VARIABLES', 'OS_FACT_KEYS') and isinstance(node.value, ast.Call) \
            and isinstance(node.value.func, ast.Name) and node.value.func.id == 'frozenset' \
            and len(node.value.args) == 1 and isinstance(node.value.args[0], ast.Set):
        try:
            value = ast.literal_eval(node.value.args[0])
        except ValueError:
            continue
        if value and all(isinstance(name, str) for name in value):
            declared[node.targets[0].id] = value
derived = set()
for task in yaml.safe_load((REPO / DERIVATION).read_text(encoding='utf-8')) or []:
    for module_name in SET_FACT & set(task if isinstance(task, dict) else ()):
        derived.update(task[module_name] if isinstance(task[module_name], dict) else ())
condition_names, condition_keys = set(), set()
shipped_conditions = [text for rel, text in sink['conditions'] if rel.startswith('setup/ansible/')]
for text in shipped_conditions:
    try:
        tree = ENVIRONMENT.parse('{{ ' + text + ' }}')
    except jinja2.TemplateSyntaxError:
        continue
    condition_names.update(node.name for node in tree.find_all(nodes.Name))
    condition_keys.update(key for key in expression_reads(tree)[1] if not returned_fact(key, returning))
if set(declared) != {'OS_VARIABLES', 'OS_FACT_KEYS'}:
    print('CALLBACK_FAIL %s does not declare both OS_VARIABLES and OS_FACT_KEYS as frozenset({...}) of names, so the '
          'names it hides a skip by cannot be read: found %s' % (CALLBACK, sorted(declared) or 'neither'))
elif len(shipped_conditions) < 500 or not derived:
    print('CALLBACK_FAIL the reader collected %d when conditions under setup/ansible/ and %d names %s sets, fewer than '
          'it was written against, so nothing is proven about the OS names' % (len(shipped_conditions), len(derived), DERIVATION))
else:
    os_variables, os_keys = declared['OS_VARIABLES'], declared['OS_FACT_KEYS']
    callback_problems = (
        ['OS_VARIABLES names %s, which no when condition under setup/ansible/ reads, so the callback hides no skip by it '
         'and the condition it was meant for reads another name' % name for name in sorted(os_variables - condition_names)]
        + ['OS_FACT_KEYS names %s, which no when condition under setup/ansible/ reads through ansible_facts' % key
           for key in sorted(os_keys - condition_keys)]
        + ['OS_VARIABLES names %s, which %s does not set, so it is no derived OS name' % (name, DERIVATION)
           for name in sorted(os_variables - derived)]
        + ['%s sets %s and a when condition reads it, and OS_VARIABLES lacks it, so a skip it decides is logged as '
           'if the person had caused it' % (DERIVATION, name) for name in sorted((derived & condition_names) - os_variables)]
        + ['a when condition reads ansible_facts[%r] and OS_FACT_KEYS lacks it: declare it there when it describes the '
           'system or the machine, or teach this check that it is a fact the person decides' % key
           for key in sorted(condition_keys - os_keys)])
    for problem in callback_problems:
        print('CALLBACK_FAIL %s %s' % (CALLBACK, problem))
    if not callback_problems:
        print('CALLBACK_OK the %d OS_VARIABLES and %d OS_FACT_KEYS of %s are each read by a when condition, the '
              'variables are the ones %s sets and conditions read, and the keys every ansible_facts key the %d '
              'conditions read' % (len(os_variables), len(os_keys), CALLBACK, DERIVATION, len(shipped_conditions)))
READS_OUT.write_text(json.dumps({'ih_fact_keys': sorted(shipped_keys | {'env'}),
                                 'ih_top_level_names': sorted(sink['top'])}), encoding='utf-8')

ANSIBLE_DIR = REPO / 'setup' / 'ansible'
WORK = READS_OUT.parent
(WORK / 'vars').symlink_to(ANSIBLE_DIR / 'vars')
lifted_tasks = list({id(entry['task']): entry for entry in lifted}.values())
facts_returned = sorted({entry['literal'] for entry in lifted if entry['literal']})
tasks = [{'name': 'Derive the OS names the way a run does', 'ansible.builtin.include_tasks': str(ANSIBLE_DIR / 'tasks' / 'derive_os_facts.yaml')},
         {'name': 'Load os_dict the way a run does', 'ansible.builtin.include_tasks': str(ANSIBLE_DIR / 'tasks' / 'load_os_dict.yaml')}]
tasks += [{'name': 'Lifted from %s: %s' % (entry['file'], entry['name']), entry['module']: entry['task'][entry['module']]}
          for entry in lifted_tasks]
tasks += [{'name': 'Ask where %s is' % name, 'ansible.builtin.debug': {
    'msg': "{{ 'IH_RETURNED' ~ '_FACT' }} %s top={{ 'defined' if lookup('ansible.builtin.vars', '%s', default='IH_ABSENT') "
           "!= 'IH_ABSENT' else 'undefined' }} facts={{ 'defined' if '%s' in ansible_facts else 'undefined' }}"
           % (name, name, name)}} for name in facts_returned]
tasks += [{'name': 'Render the read at %s' % read['loc'],
           'block': [{'name': 'Render %s' % read['loc'],
                      'ansible.builtin.debug': {'msg': "{{ 'IH_RETURNED' ~ '_READ' }} %s %s" % (read['loc'], read['source'])}}],
           'rescue': [{'name': 'Report the read at %s that does not render' % read['loc'],
                       'ansible.builtin.debug': {'msg': "{{ 'IH_RETURNED' ~ '_READ_FAILED' }} %s "
                                                        "{{ ansible_failed_result.msg | default('') }}" % read['loc']}}]}
          for read in sink['returned_reads']]
tasks.append({'name': 'Say how many answers the shell must find', 'ansible.builtin.debug': {
    'msg': "{{ 'IH_RETURNED' ~ '_EXPECT' }} tasks=%d facts=%d reads=%d" % (len(lifted_tasks), len(facts_returned), len(sink['returned_reads']))}})
(WORK / 'returned_play.yaml').write_text(json.dumps([{
    'hosts': 'localhost', 'connection': 'local', 'gather_facts': True,
    'vars_files': [str(ANSIBLE_DIR / 'group_vars' / 'all.yaml')], 'tasks': tasks}], default=str), encoding='utf-8')
PYEOF
)" || report_status=$?
assert_python_ran "${report_status}" "${LABEL}"

while IFS= read -r line; do
    case "${line}" in
        CALLBACK_OK*)   pass "${line#CALLBACK_OK }" ;;
        CALLBACK_FAIL*) fail "the callback hides a skip as not for this OS only by the OS names the conditions read" "${line#CALLBACK_FAIL }" ;;
        OK*)   pass "${line#OK }" ;;
        FAIL*) fail "the playbook reads facts only through ansible_facts" "${line#FAIL }" ;;
        *)     [[ -n "${line}" ]] && fail "the top-level fact reader printed something unexpected" "${line}" ;;
    esac
done <<<"${report}"

if [[ ! -s "${work_dir}/reads.json" ]]; then
    fail "the reader handed the runtime half the facts the playbook reads" "nothing was written to reads.json"
    finish "${LABEL}"
fi

# --- the runtime half ------------------------------------------------------------------------------

cat >"${work_dir}/play.yaml" <<EOF
- hosts: localhost
  connection: local
  gather_facts: true
  vars_files:
    - ${ANSIBLE_DIR}/group_vars/all.yaml
  tasks:
    - name: Ask whether the facts are injected as top-level variables
      ansible.builtin.debug:
        msg: "IH_INJECTION ansible_env={{ 'undefined' if ansible_env is undefined else 'defined' }} env={{ 'defined' if ansible_facts['env'] is defined else 'undefined' }}"
    - name: Render non_root_user out of the shipped group_vars/all.yaml
      ansible.builtin.debug:
        msg: "IH_NON_ROOT_USER={{ non_root_user }}"
      ignore_errors: true
    - name: Ask for every key the playbook reads through ansible_facts
      ansible.builtin.debug:
        msg: "IH_FACT_KEY {{ item }} {{ 'resolves' if item in ansible_facts else 'UNDEFINED' }}"
      loop: "{{ ih_fact_keys }}"
    - name: Ask for every top-level fact name the reader found
      ansible.builtin.debug:
        msg: "IH_TOP_LEVEL {{ item }} {{ 'UNDEFINED' if lookup('ansible.builtin.vars', item, default='IH_ABSENT') == 'IH_ABSENT' else 'resolves' }}"
      loop: "{{ ih_top_level_names }}"
EOF

play_status=0
play_out="$(ANSIBLE_STDOUT_CALLBACK=default ANSIBLE_FORCE_COLOR=0 \
    ansible-playbook -i localhost, "${work_dir}/play.yaml" -e "@${work_dir}/reads.json" 2>&1)" || play_status=$?

if [[ ${play_status} -ne 0 ]]; then
    fail "the play that renders the facts with ANSIBLE_INJECT_FACT_VARS=${ANSIBLE_INJECT_FACT_VARS:-unset} finished" \
         "ansible-playbook exited ${play_status}: $(grep -E 'fatal:|ERROR|undefined' <<<"${play_out}" | sed -n 1,3p | tr '\n' ' ')"
    finish "${LABEL}"
fi

injection="$(grep -oE 'IH_INJECTION ansible_env=[a-z]+ env=[a-z]+' <<<"${play_out}" | sed -n 1p || true)"
if [[ "${injection}" == "IH_INJECTION ansible_env=undefined env=defined" ]]; then
    pass "with ANSIBLE_INJECT_FACT_VARS=${ANSIBLE_INJECT_FACT_VARS:-unset} ansible_env is undefined and ansible_facts['env'] is defined, so every lifted task in the gate reads facts the way a future ansible-core gives them"
else
    fail "every check runs ansible-playbook with the facts not injected" \
         "ANSIBLE_INJECT_FACT_VARS is ${ANSIBLE_INJECT_FACT_VARS:-unset} here where e2e/lib/common.sh must export False, and the play answered '${injection:-nothing}'"
fi

cat >"${work_dir}/cfg_play.yaml" <<'EOF'
- hosts: localhost
  connection: local
  gather_facts: true
  tasks:
    - name: Ask whether the shipped ansible.cfg alone keeps the facts from being injected
      ansible.builtin.debug:
        msg: "IH_CFG_INJECTION ansible_env={{ 'undefined' if ansible_env is undefined else 'defined' }} env={{ 'defined' if ansible_facts['env'] is defined else 'undefined' }}"
EOF

cfg_status=0
cfg_out="$(env -u ANSIBLE_INJECT_FACT_VARS ANSIBLE_CONFIG="${ANSIBLE_DIR}/ansible.cfg" ANSIBLE_STDOUT_CALLBACK=default \
    ANSIBLE_CACHE_PLUGIN=memory ANSIBLE_FORCE_COLOR=0 ansible-playbook -i localhost, "${work_dir}/cfg_play.yaml" 2>&1)" \
    || cfg_status=$?
cfg_injection="$(grep -oE 'IH_CFG_INJECTION ansible_env=[a-z]+ env=[a-z]+' <<<"${cfg_out}" | sed -n 1p || true)"
if [[ ${cfg_status} -eq 0 && "${cfg_injection}" == "IH_CFG_INJECTION ansible_env=undefined env=defined" ]]; then
    pass "setup/ansible/ansible.cfg alone, with ANSIBLE_INJECT_FACT_VARS unset, keeps ansible_env undefined and ansible_facts['env'] defined, so every run setup.sh starts reads facts the way the gate does"
elif [[ ${cfg_status} -ne 0 ]]; then
    fail "the play that reads setup/ansible/ansible.cfg alone finished" \
         "ansible-playbook exited ${cfg_status}: $(grep -E 'ERROR|fatal:' <<<"${cfg_out}" | sed -n 1,2p | tr '\n' ' ')"
else
    fail "setup/ansible/ansible.cfg keeps the facts from being injected in every run setup.sh starts" \
         "with ANSIBLE_INJECT_FACT_VARS unset and ANSIBLE_CONFIG=setup/ansible/ansible.cfg the play answered '${cfg_injection:-nothing}', so inject_facts_as_vars = False is missing from its [defaults]"
fi

expected_user="${SUDO_USER:-$(id -un)}"
rendered_user="$(grep -oE 'IH_NON_ROOT_USER=[^"]*' <<<"${play_out}" | sed -n 1p || true)"
if [[ "${rendered_user}" == "IH_NON_ROOT_USER=${expected_user}" ]]; then
    pass "group_vars/all.yaml renders non_root_user as ${expected_user} with the facts not injected"
else
    fail "group_vars/all.yaml renders non_root_user with the facts not injected" \
         "expected ${expected_user}, got '${rendered_user#IH_NON_ROOT_USER=}': $(grep -oE "'[A-Za-z_]+' is undefined" <<<"${play_out}" | sort -u | tr '\n' ' ')"
fi

mapfile -t fact_lines < <(grep -oE 'IH_FACT_KEY [a-z0-9_]+ [A-Za-z]+' <<<"${play_out}" | sort -u)
absent=()
for entry in "${fact_lines[@]}"; do
    read -r _ key answer <<<"${entry}"
    [[ "${answer}" == resolves ]] || absent+=("${key}")
done
if [[ ${#fact_lines[@]} -lt 2 ]]; then
    fail "the play asked for the keys the playbook reads through ansible_facts" "it answered ${#fact_lines[@]} keys"
elif [[ ${#absent[@]} -eq 0 ]]; then
    pass "every one of the ${#fact_lines[@]} keys the playbook reads through ansible_facts is one this machine's facts carry"
else
    fail "every key the playbook reads through ansible_facts is one this machine's facts carry" \
         "absent: ${absent[*]}, so the read names no fact or a fact of another system"
fi

mapfile -t top_lines < <(grep -oE 'IH_TOP_LEVEL ansible_[a-z0-9_]+ [A-Za-z]+' <<<"${play_out}" | sort -u)
undefined_reads=()
for entry in "${top_lines[@]}"; do
    read -r _ name answer <<<"${entry}"
    [[ "${answer}" == UNDEFINED ]] && undefined_reads+=("${name}")
done
if [[ ${#undefined_reads[@]} -eq 0 ]]; then
    pass "no top-level fact name the playbook or a fixture reads comes back undefined with the facts not injected"
else
    fail "every top-level name the playbook and the fixtures read resolves with the facts not injected" \
         "undefined: ${undefined_reads[*]}, so every task reading one stops the play once ansible-core turns INJECT_FACTS_AS_VARS off"
fi

returned_status=0
returned_out="$(ANSIBLE_STDOUT_CALLBACK=default ANSIBLE_FORCE_COLOR=0 \
    ansible-playbook -i localhost, "${work_dir}/returned_play.yaml" 2>&1)" || returned_status=$?
expected="$(grep -oE 'IH_RETURNED_EXPECT tasks=[0-9]+ facts=[0-9]+ reads=[0-9]+' <<<"${returned_out}" | sed -n 1p || true)"
if [[ ${returned_status} -ne 0 || -z "${expected}" ]]; then
    fail "the play that runs every shipped getent task and renders every read of the facts it returns finished" \
         "ansible-playbook exited ${returned_status}: $(grep -E 'fatal:|ERROR|undefined' <<<"${returned_out}" | sed -n 1,3p | tr '\n' ' ')"
    finish "${LABEL}"
fi
read -r _ want_tasks want_facts want_reads <<<"${expected}"
want_tasks="${want_tasks#tasks=}" want_facts="${want_facts#facts=}" want_reads="${want_reads#reads=}"

mapfile -t fact_answers < <(grep -oE 'IH_RETURNED_FACT [a-z0-9_]+ top=[a-z]+ facts=[a-z]+' <<<"${returned_out}" | sort -u)
injected=()
for entry in "${fact_answers[@]}"; do
    read -r _ name top facts <<<"${entry}"
    [[ "${top}" == top=undefined && "${facts}" == facts=defined ]] || injected+=("${name} ${top} ${facts}")
done
if [[ ${#fact_answers[@]} -ne ${want_facts} || ${want_facts} -lt 1 ]]; then
    fail "the play asked where every fact the ${want_tasks} lifted getent tasks return is" \
         "it answered ${#fact_answers[@]} of ${want_facts} facts"
elif [[ ${#injected[@]} -eq 0 ]]; then
    pass "after the ${want_tasks} getent tasks of setup/ansible/ and e2e/tier3/ ran as written, each of the ${want_facts} facts they return is in ansible_facts and no variable of its own"
else
    fail "a fact a getent task returns is only in ansible_facts with the facts not injected" \
         "found: ${injected[*]}"
fi

mapfile -t rendered < <(grep -oE 'IH_RETURNED_READ [^ ]+:[0-9]+ ' <<<"${returned_out}" | sort -u)
mapfile -t unrendered < <(grep -oE 'IH_RETURNED_READ_FAILED [^ ]+:[0-9]+ [^"]*' <<<"${returned_out}" | sort -u)
for entry in "${unrendered[@]}"; do
    read -r _ location message <<<"${entry}"
    fail "every read of a fact a getent task returns renders with the facts not injected" "${location}: ${message}"
done
if [[ $(( ${#rendered[@]} + ${#unrendered[@]} )) -ne ${want_reads} ]]; then
    fail "the play rendered every read of a fact a getent task returns" \
         "it answered for $(( ${#rendered[@]} + ${#unrendered[@]} )) of ${want_reads} reads"
elif [[ ${#unrendered[@]} -eq 0 ]]; then
    pass "every one of the ${want_reads} reads under setup/ansible/ and e2e/tier3/ of a fact a getent task returns renders after that task, with the facts not injected"
fi

finish "${LABEL}"
