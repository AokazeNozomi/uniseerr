"""dlsite-async API methods with a per-call, host-mediated HTTP session."""
import json
from urllib.parse import urlencode
from dlsite_async import DlsiteAPI, PlayAPI


class Response:
    def __init__(self, value):
        self.value = value

    def json(self):
        return self.value


class Catalog(DlsiteAPI):
    def __init__(self, request, storefront):
        self.request = request
        self.storefront = storefront
        self.locale = None
        self.rows = []

    async def get(self, url, *, params):
        url = url.replace("/maniax/", "/" + self.storefront + "/")
        response = await self.request(url=url + "?" + urlencode(params))
        if response["status"] == 404:
            return Response([])
        if response["status"] != 200:
            raise ValueError()
        data = json.loads(response["body"].strip() or "[]")
        self.rows = data if isinstance(data, list) else [data] if data else []
        return Response(self.rows)


class Library(PlayAPI):
    def __init__(self, request):
        self.request = request
        self.locale = "en_US"

    async def get(self, url, *, params):
        result = await self.request(url=url + "?" + urlencode(params),
                                    referer="https://play.dlsite.com/")
        if result["status"] != 200:
            raise ValueError()
        data = json.loads(result["body"])
        return Response(data)

    async def post(self, url, **kwargs):
        batch = kwargs["json"]
        result = await self.request(url=url, referer="https://play.dlsite.com/",
                                    body=json.dumps(batch))
        if result["status"] != 200:
            raise ValueError()
        data = json.loads(result["body"])
        if any(row["workno"] not in batch for row in data["works"]):
            raise ValueError()
        return Response(data)


async def invoke(plan, request):
    if plan["python"] == "product":
        api = Catalog(request, plan["storefront"])
        works = await api.product(workno=plan["code"])
        rows = []
        for work, raw in zip(works, api.rows):
            if work.product_id != plan["code"]:
                raise ValueError()
            rows.append({**raw, "work_name": work.work_name,
                         "age_category": int(work.age_category),
                         "work_type": work.work_type.value if work.work_type else None})
    elif plan["python"] == "purchases":
        api = Library(request)
        rows = []
        async for work, date in api.purchases():
            rows.append(dict(workno=work.product_id, name=work.work_name,
                             maker_name=work.circle or work.brand or work.maker_name,
                             work_type=work.work_type.value if work.work_type else None,
                             age_category=int(work.age_category),
                             work_files={"main": work.work_image},
                             sales_date=date.isoformat() if date else None))
    else:
        raise ValueError()
    return {"status": 200, "body": json.dumps(rows)}
