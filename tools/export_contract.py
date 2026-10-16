"""从当前 API 实现生成契约，不启动服务、不访问业务数据库。"""

import json
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "services" / "api"))
from roomguard.config import Settings
from roomguard.main import create_app


app = create_app(Settings(database_url="sqlite:///:memory:"))
destination = ROOT / "contracts" / "openapi.json"
destination.parent.mkdir(exist_ok=True)
destination.write_text(json.dumps(app.openapi(), ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
app.state.store.engine.dispose()
print(destination)
