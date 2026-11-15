from __future__ import annotations
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

root: Path = Path(__file__).resolve().parents[1]
compiler: str = os.environ.get('CC', 'clang')
flags: list[str] = ['-x','c','-Wall','-Wextra','-Werror']
with tempfile.TemporaryDirectory(prefix='devin-tests-') as directory:
  out: Path = Path(directory)
  for name in ['account_policy_test','usage_policy_test']:
    subprocess.run([compiler,*flags,str(root/'Tests'/f'{name}.c'),'-pthread','-lm','-o',str(out/name)],check=True)
    subprocess.run([str(out/name)],check=True)
  subprocess.run([compiler,*flags,'-DDIRECTCLIENT_WIRE_TEST',str(root/'Sources/DirectClient.m'),'-o',str(out/'wire')],check=True)
  subprocess.run([str(out/'wire')],check=True)
  subprocess.run([compiler,*flags,'-shared','-fPIC',str(root/'Tests/tool_runtime.c'),'-o',str(out/'tool_runtime.so')],check=True)
  shutil.copy2(root/'Tests/test_tool_runtime.py',out/'test_tool_runtime.py')
  subprocess.run([sys.executable,'-S',str(out/'test_tool_runtime.py')],check=True)
