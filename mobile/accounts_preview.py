"""使用与监测页相同的回环和字体限制，单独预览账号与配对。"""
from pathlib import Path
import sys

if __name__ == '__main__':
    here = Path(__file__).resolve().parent
    sys.path.insert(0, str(here))
    import preview
    preview.ROOT = here / 'build' / 'accounts-web'
    preview.main()
