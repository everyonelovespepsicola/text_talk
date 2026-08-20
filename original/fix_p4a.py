import os

paths = [
    '.buildozer/android/platform/python-for-android/pythonforandroid/recipes/python3/__init__.py',
    '.buildozer/android/platform/python-for-android/pythonforandroid/recipes/hostpython3/__init__.py'
]

for p in paths:
    if os.path.exists(p):
        with open(p, 'r') as f:
            code = f.read()
        code = code.replace("version = '3.14.2'", "version = '3.11.9'")
        code = code.replace('version = "3.14.2"', 'version = "3.11.9"')
        with open(p, 'w') as f:
            f.write(code)
        print(f"SUCCESS: Pinned {p} version to 3.11.9")
    else:
        print(f"Path not found: {p}")
