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

    def request(self, method: str, path: str, payload=None, params=None):
        if time.time() - self.token_created > 600:
            self._refresh()
        response = self.session.request(method, BASE + path, json=payload, params=params, timeout=45)
        if response.status_code >= 400:
            raise RuntimeError(f"ASC HTTP {response.status_code} bei {method} {path}")
        if not response.content:
            return None
        return response.json()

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
    if build_id not in asc.group_build_ids():
        asc.request("POST", f"/v1/builds/{build_id}/relationships/betaGroups", {
            "data": [{"type": "betaGroups", "id": GROUP_ID}]
        })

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
