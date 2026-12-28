#!/usr/bin/env python3
import argparse
import base64
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class ValidationFailure(RuntimeError):
    pass


def read_text(path):
    return path.read_bytes().decode('utf-8').replace('\r\n', '\n').replace('\r', '\n')


def run_command(arguments, cwd=None, env=None, check=True):
    result = subprocess.run(
        [str(argument) for argument in arguments],
        cwd=cwd,
        env=env,
        text=True,
        capture_output=True,
    )
    if check and result.returncode != 0:
        command = ' '.join(str(argument) for argument in arguments)
        raise ValidationFailure(
            f"Commande en échec ({result.returncode}) : {command}\n{result.stdout}\n{result.stderr}"
        )
    return result


def here_string(source, variable):
    pattern = re.compile(
        rf"^[ \t]*\${re.escape(variable)}\s*=\s*@'\n(.*?)\n'@",
        re.MULTILINE | re.DOTALL,
    )
    matches = list(pattern.finditer(source))
    if len(matches) != 1:
        raise ValidationFailure(f"Here-string PowerShell attendue une fois : {variable} ({len(matches)} trouvée(s))")
    return matches[0].group(1)


def replace_placeholders(text, replacements, allowed=()):
    for name, value in replacements.items():
        text = text.replace(f'__{name}__', value)
    leftovers = sorted(set(re.findall(r'__[A-Z][A-Z0-9_]*__', text)) - set(allowed))
    if leftovers:
        raise ValidationFailure(f"Placeholders non résolus : {', '.join(leftovers)}")
    return text


def agent_base64(name):
    path = ROOT / 'opencode' / 'agents' / f'{name}.md'
    text = read_text(path).replace('__MODEL__', 'test/model')
    return base64.b64encode(text.encode('utf-8')).decode('ascii')


def render_user_data(source):
    return replace_placeholders(
        here_string(source, 'UserDataTemplate'),
        {
            'NAME': 'devbox',
            'PUBKEY': 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITest test',
            'IDLE_MINUTES': '15',
        },
    )


def render_opencode_setup(source):
    return replace_placeholders(
        here_string(source, 'setup'),
        {
            'PORT': '49374',
            'DS_RES': '',
            'DS_DEP': '',
            'OPENCODE_VERSION': '2.6.7',
            'ORCH_B64': agent_base64('orchestrateur'),
            'EXEC_B64': agent_base64('executant'),
        },
        allowed={'__MODEL__'},
    )


def embedded_bash_scripts(user_data):
    pattern = re.compile(r"cat > ([^\n]+) <<'EOF'\n(.*?)\nEOF", re.DOTALL)
    scripts = []
    for match in pattern.finditer(user_data):
        target, body = match.group(1), match.group(2) + '\n'
        first_line = body.splitlines()[0] if body.splitlines() else ''
        if first_line.startswith('#!') and ('bash' in first_line or first_line.endswith('/sh')):
            scripts.append((target, body))
    return scripts


def check_bash(directory, label, text, shellcheck):
    path = directory / (re.sub(r'[^A-Za-z0-9_.-]+', '_', label).strip('_') + '.sh')
    path.write_text(text, encoding='utf-8')
    run_command(['bash', '-n', str(path)])
    if shellcheck:
        if not shutil.which('shellcheck'):
            raise ValidationFailure('ShellCheck demandé mais introuvable')
        run_command(['shellcheck', '--shell=bash', '--severity=error', str(path)])


def scalar(value):
    value = value.strip()
    if len(value) >= 2 and value[0] == '"' and value[-1] == '"':
        return json.loads(value)
    if len(value) >= 2 and value[0] == "'" and value[-1] == "'":
        return value[1:-1].replace("''", "'")
    return value


def agent_rules(path):
    parts = read_text(path).split('---', 2)
    if len(parts) != 3 or parts[0].strip():
        raise ValidationFailure(f"Frontmatter absent ou invalide : {path}")
    if not re.search(r'(?m)^permissions:\s*$', parts[1]):
        raise ValidationFailure(f"Bloc permissions absent : {path}")
    rules = []
    current = None
    for line in parts[1].splitlines():
        match = re.match(r'^\s*-\s+action:\s*(.*?)\s*$', line)
        if match:
            current = {'action': scalar(match.group(1))}
            rules.append(current)
            continue
        match = re.match(r'^\s+(resource|effect):\s*(.*?)\s*$', line)
        if match and current is not None:
            current[match.group(1)] = scalar(match.group(2))
    if not rules:
        raise ValidationFailure(f"Aucune règle de permission : {path}")
    seen = set()
    for rule in rules:
        if set(rule) != {'action', 'resource', 'effect'}:
            raise ValidationFailure(f"Règle incomplète dans {path} : {rule}")
        if not all(isinstance(value, str) and value for value in rule.values()):
            raise ValidationFailure(f"Valeur de règle invalide dans {path} : {rule}")
        if rule['effect'] not in {'allow', 'deny', 'ask'}:
            raise ValidationFailure(f"Effet invalide dans {path} : {rule}")
        key = (rule['action'], rule['resource'])
        if key in seen:
            raise ValidationFailure(f"Règle dupliquée dans {path} : {key}")
        seen.add(key)
    return rules


def validate_agents():
    paths = sorted((ROOT / 'opencode' / 'agents').glob('*.md'))
    if not paths:
        raise ValidationFailure('Aucun agent OpenCode trouvé')
    count = 0
    for path in paths:
        count += len(agent_rules(path))
    return count


def validate_policy():
    readme = read_text(ROOT / 'README.md')
    match = re.search(r"cat > devbox-policy\.json <<EOF\n(.*?)\nEOF", readme, re.DOTALL)
    if not match:
        raise ValidationFailure('Politique IAM du README introuvable')
    try:
        policy = json.loads(match.group(1))
    except json.JSONDecodeError as error:
        raise ValidationFailure(f'Politique IAM JSON invalide : {error}') from error
    if policy.get('Version') != '2012-10-17' or not isinstance(policy.get('Statement'), list):
        raise ValidationFailure('Structure de politique IAM invalide')
    if not policy['Statement']:
        raise ValidationFailure('Politique IAM sans statement')
    for statement in policy['Statement']:
        if not isinstance(statement, dict) or statement.get('Effect') not in {'Allow', 'Deny'}:
            raise ValidationFailure(f'Statement IAM invalide : {statement}')
        if not ({'Action', 'NotAction'} & set(statement)) or not ({'Resource', 'NotResource'} & set(statement)):
            raise ValidationFailure(f'Statement IAM incomplet : {statement}')
    return len(policy['Statement'])


def write_executable(path, text):
    path.write_text(text, encoding='utf-8')
    path.chmod(0o755)


def cleanup_fixture(root, cleanup):
    fake_bin = root / 'bin'
    fake_bin.mkdir()
    docker_log = root / 'docker.log'
    write_executable(
        fake_bin / 'docker',
        '#!/bin/bash\nprintf \'%s\\n\' "$*" >> "$DOCKER_LOG"\nif [ "${1:-}" = system ] && [ "${2:-}" = df ]; then\n  printf \'Images\\nLocal Volumes\\nBuild Cache\\n\'\nfi\nexit 0\n',
    )
    write_executable(fake_bin / 'gh', '#!/bin/bash\nexit 0\n')
    write_executable(fake_bin / 'logger', '#!/bin/bash\nexit 0\n')
    home = root / 'home'
    ubuntu = home / 'ubuntu'
    repo = ubuntu / 'projets' / 'repo'
    worktree = ubuntu / 'projets' / 'wt'
    origin = root / 'origin.git'
    repo.mkdir(parents=True)
    env = os.environ.copy()
    env.update({
        'HOME': str(home),
        'PATH': str(fake_bin) + os.pathsep + env['PATH'],
        'DOCKER_LOG': str(docker_log),
        'GIT_CONFIG_NOSYSTEM': '1',
        'LC_ALL': 'C',
    })
    run_command(['git', 'init', '--bare', str(origin)], env=env)
    run_command(['git', 'init', '-b', 'main', str(repo)], env=env)
    run_command(['git', '-C', str(repo), 'config', 'user.email', 'ci@example.invalid'], env=env)
    run_command(['git', '-C', str(repo), 'config', 'user.name', 'CI'], env=env)
    (repo / 'file.txt').write_text('base\n', encoding='utf-8')
    run_command(['git', '-C', str(repo), 'add', 'file.txt'], env=env)
    dated_env = env.copy()
    dated_env.update({
        'GIT_AUTHOR_DATE': '2001-01-01T00:00:00Z',
        'GIT_COMMITTER_DATE': '2001-01-01T00:00:00Z',
    })
    run_command(['git', '-C', str(repo), 'commit', '-m', 'base'], env=dated_env)
    run_command(['git', '-C', str(repo), 'remote', 'add', 'origin', str(origin)], env=env)
    run_command(['git', '-C', str(repo), 'push', '-u', 'origin', 'main'], env=env)
    run_command(['git', '-C', str(repo), 'branch', 'wt'], env=env)
    run_command(['git', '-C', str(repo), 'worktree', 'add', str(worktree), 'wt'], env=env)
    old = 978307200
    for log in repo.glob('.git/**/logs/HEAD'):
        os.utime(log, (old, old))
    script = root / 'cleanup.sh'
    script.write_text(cleanup.replace('/home/ubuntu', str(ubuntu)), encoding='utf-8')
    script.chmod(0o755)
    return script, worktree, env, docker_log, root


def cleanup_case(cleanup, dry_run):
    with tempfile.TemporaryDirectory() as temporary:
        script, worktree, env, docker_log, cwd = cleanup_fixture(Path(temporary), cleanup)
        arguments = ['bash', str(script)]
        if dry_run:
            arguments.append('--test')
        result = run_command(arguments, cwd=cwd, env=env, check=False)
        if result.returncode != 0:
            raise ValidationFailure(f"Échec du harnais cleanup (dry_run={dry_run}) :\n{result.stdout}\n{result.stderr}")
        if dry_run:
            if not worktree.exists():
                raise ValidationFailure('Le mode --test a supprimé un worktree')
            if 'supprimerait' not in result.stdout:
                raise ValidationFailure(f"Candidat cleanup absent du mode --test :\n{result.stdout}")
            if 'prune' in docker_log.read_text(encoding='utf-8'):
                raise ValidationFailure('Le mode --test a appelé une commande Docker prune')
        elif worktree.exists():
            raise ValidationFailure(f"Le worktree propre n'a pas été supprimé :\n{result.stdout}\n{result.stderr}")


def validate_cleanup(cleanup):
    cleanup_case(cleanup, dry_run=True)
    cleanup_case(cleanup, dry_run=False)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--shellcheck', action='store_true')
    arguments = parser.parse_args()
    try:
        source = read_text(ROOT / 'DevBox.ps1')
        user_data = render_user_data(source)
        if len(user_data.encode('utf-8')) > 16000:
            raise ValidationFailure(f"user-data trop volumineux : {len(user_data.encode('utf-8'))} octets")
        setup = render_opencode_setup(source)
        scripts = embedded_bash_scripts(user_data)
        cleanup = [body for target, body in scripts if target == '/usr/local/bin/devbox-menage']
        if len(cleanup) != 1:
            raise ValidationFailure('Script devbox-menage introuvable ou dupliqué')
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            check_bash(directory, 'user-data', user_data, arguments.shellcheck)
            check_bash(directory, 'opencode-setup', setup, arguments.shellcheck)
            for index, (target, body) in enumerate(scripts):
                check_bash(directory, f'embedded-{index}-{target}', body, arguments.shellcheck)
        rule_count = validate_agents()
        statement_count = validate_policy()
        validate_cleanup(cleanup[0])
    except (ValidationFailure, OSError, UnicodeError, json.JSONDecodeError) as error:
        print(f'ÉCHEC : {error}', file=sys.stderr)
        return 1
    print(
        f'Validation statique OK : user-data {len(user_data.encode("utf-8"))} octets, '
        f'{len(scripts)} scripts Bash imbriqués, {rule_count} règles OpenCode, '
        f'{statement_count} statements IAM, cleanup dry-run/suppression OK'
    )
    if not arguments.shellcheck:
        print('ShellCheck non demandé / non exécuté')
    return 0


if __name__ == '__main__':
    sys.exit(main())
