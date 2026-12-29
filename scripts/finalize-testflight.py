#!/usr/bin/env python3
"""Prüft den frisch hochgeladenen Build und weist ihn der internen Gruppe zu.

Benötigt die vorhandenen ASC-Secrets als Environment Variablen. Es werden keine
Tokens, Schlüssel oder Antwortinhalte protokolliert.
"""
from __future__ import annotations

import os
import re
import sys
import time
from pathlib import Path

import jwt
import requests

APP_ID = os.environ.get("APP_STORE_CONNECT_APP_ID", "6853180868")
GROUP_ID = os.environ.get("TESTFLIGHT_GROUP_ID", "5d197f2b-f9bf-4a49-ab7d-3459fa596e86")
BASE = "https://api.appstoreconnect.apple.com"


def project_version() -> str:
    configured = os.environ.get("BUILD_NUMBER")
    if configured:
        return configured
    text = Path("ios/project.yml").read_text(encoding="utf-8")
    match = re.search(r"CURRENT_PROJECT_VERSION:\s*[\"']?([^\"'\n]+)", text)
    if not match:
        raise RuntimeError("CURRENT_PROJECT_VERSION fehlt in ios/project.yml")
    return match.group(1).strip()


class ASC:
    def __init__(self) -> None:
        self.key_id = os.environ["ASC_API_KEY_ID"]
        self.issuer = os.environ["ASC_API_ISSUER_ID"]
        self.pem = os.environ["ASC_API_KEY_PEM"]
        self.token = ""
        self.token_created = 0.0
        self.session = requests.Session()
        self._refresh()

    def _refresh(self) -> None:
        # Bewusst ohne iat: dieses ASC-Konto akzeptiert nur iss + exp + aud.
        self.token = jwt.encode(
            {"iss": self.issuer, "exp": int(time.time()) + 1200, "aud": "appstoreconnect-v1"},
            self.pem,
            algorithm="ES256",
            headers={"kid": self.key_id},
        )
        self.token_created = time.time()
        self.session.headers.update({
            "Authorization": "Bearer " + self.token,
            "Accept": "application/json",
            "Content-Type": "application/json",
        })

    def request_with_status(self, method: str, path: str, payload=None, params=None):
        if time.time() - self.token_created > 600:
            self._refresh()
        response = self.session.request(method, BASE + path, json=payload, params=params, timeout=45)
        if response.status_code >= 400 or not response.content:
            return response.status_code, None
        return response.status_code, response.json()

    def request(self, method: str, path: str, payload=None, params=None):
        status, data = self.request_with_status(method, path, payload, params)
        if status >= 400:
            raise RuntimeError(f"ASC HTTP {status} bei {method} {path}")
        return data

    def assign_to_group(self, build_id: str) -> None:
        """Weist die Gruppe zu und wartet auf ASCs kurze Konsistenzverzögerung.

        Kurz nach VALID kann ASC die Build-Ressource zwar bereits per GET
        liefern, die Relationship aber noch mit 404 beantworten. Nur diese
        transienten Zustände werden wiederholt; Berechtigungsfehler bleiben
        sofort sichtbar.
        """
        path = f"/v1/builds/{build_id}/relationships/betaGroups"
        payload = {"data": [{"type": "betaGroups", "id": GROUP_ID}]}
        delays = (10, 20, 40, 80, 160)
        for attempt in range(len(delays) + 1):
            if build_id in self.group_build_ids():
                return
            status, _ = self.request_with_status("POST", path, payload)
            if status < 400:
                return
            if status not in {404, 409, 503} or attempt == len(delays):
                raise RuntimeError(f"ASC HTTP {status} bei POST {path}")
            time.sleep(delays[attempt])

    def builds(self):
        result = self.request("GET", "/v1/builds", params={
            "filter[app]": APP_ID,
            "limit": 200,
            "sort": "-uploadedDate",
        })
        return result.get("data", [])

    def group_build_ids(self):
        result = self.request("GET", f"/v1/betaGroups/{GROUP_ID}/builds", params={"limit": 200})
        return {item.get("id") for item in result.get("data", [])}


def wait_for_build(asc: ASC, build_number: str):
    deadline = time.time() + 30 * 20
    while time.time() < deadline:
        candidates = [
            item for item in asc.builds()
            if str(item.get("attributes", {}).get("version")) == build_number
        ]
        if candidates:
            build = candidates[0]
            state = build.get("attributes", {}).get("processingState")
            print(f"build {build_number}: {state}", flush=True)
            if state == "VALID":
                return build
            if state in {"FAILED", "INVALID"}:
                raise RuntimeError(f"Build {build_number} ist {state}")
        time.sleep(20)
    raise RuntimeError(f"Build {build_number} wurde nicht rechtzeitig VALID")


def finalize() -> None:
    build_number = project_version()
    asc = ASC()
    build = wait_for_build(asc, build_number)
    build_id = build["id"]
    attributes = build.get("attributes", {})
    if attributes.get("usesNonExemptEncryption") is not False:
        asc.request("PATCH", f"/v1/builds/{build_id}", {
            "data": {
                "type": "builds",
                "id": build_id,
                "attributes": {"usesNonExemptEncryption": False},
            }
        })
    asc.assign_to_group(build_id)

    # Unabhängige Endprüfung, nicht nur der Status des PATCH/POST.
    result = asc.request("GET", f"/v1/builds/{build_id}")
    final = result["data"]
    final_attributes = final.get("attributes", {})
    assigned = build_id in asc.group_build_ids()
    valid = final_attributes.get("processingState") == "VALID"
    encryption_off = final_attributes.get("usesNonExemptEncryption") is False
    print(f"final build {build_number}: VALID={valid}, encryption_false={encryption_off}, group={assigned}", flush=True)
    if not (valid and encryption_off and assigned):
        raise RuntimeError("ASC-Endprüfung nicht bestanden")


if __name__ == "__main__":
    try:
        finalize()
    except (KeyError, RuntimeError, requests.RequestException, jwt.PyJWTError) as error:
        print(f"TestFlight-Finalisierung fehlgeschlagen: {error}", file=sys.stderr)
        sys.exit(1)
