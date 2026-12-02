# Static API-name check against Ketho's vscode-wow-api annotations (git clone https://github.com/Ketho/vscode-wow-api).
# usage: python3 api_audit.py <path to vscode-wow-api/Annotations> <AlchemistsCookbook.lua>
# Lists every global / C_ namespace function / widget method the add-on calls and where it is documented.
import re, sys, os
ann, src = sys.argv[1], sys.argv[2]
text = ""
for root, _, files in os.walk(ann):
    for f in files:
        if f.endswith(".lua"): text += open(os.path.join(root, f), errors="ignore").read()
code = open(src).read()
code = re.sub(r'--[^\n]*', '', re.sub(r'"(\\.|[^"\\\n])*"', '""', code))
globs = set(re.findall(r'(?<![.:\w])(Get\w+|Is\w+|Set\w+|Create\w+|InCombatLockdown|HandleModifiedItemClick|C_\w+\.\w+)\b', code))
for name in sorted(globs):
    if name.startswith("C_"):
        ns, fn = name.split(".")
        found = re.search(r'function %s\.%s\b' % (ns, fn), text)
    else:
        found = re.search(r'function %s\(' % name, text)
    print(("ok      " if found else "MISSING ") + name)
methods = set(re.findall(r':(\w+)\(', code))
for m in sorted(methods):
    found = re.search(r'function \w+:%s\(' % m, text) or re.search(r'\b%s\b' % m, text)
    if not found: print("MISSING method :" + m)
