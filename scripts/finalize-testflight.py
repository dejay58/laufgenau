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
TRANSIENT_STATUSES = {404, 409, 429, 503}
RETRY_DELAYS = (10, 20, 40, 80, 160)


class ASCError(RuntimeError):
    def __init__(self, status: int, method: str, path: str) -> None:
        self.status = status
        super().__init__(f"ASC HTTP {status} bei {method} {path}")


def project_version() -> str:
    configured = os.environ.get("BUILD_NUMBER")
    if configured:
        return configured
    text = Path("ios/project.yml").read_text(encoding="utf-8")
    match = re.search(r"CURRENT_PROJECT_VERSION:\s*[\"']?([^\"'\n]+)", text)
    if not match:
        raise RuntimeError("CURRENT_PROJECT_VERSION fehlt in ios/project.yml")
    return match.group(1).strip()


def project_marketing_version() -> str | None:
    text = Path("ios/project.yml").read_text(encoding="utf-8")
    match = re.search(r"MARKETING_VERSION:\s*[\"']?([^\"'\n]+)", text)
    return match.group(1).strip() if match else None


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
            raise ASCError(status, method, path)
        return data

    def builds(self, build_number: str):
        result = self.request("GET", "/v1/builds", params={
            "filter[app]": APP_ID,
            "filter[version]": build_number,
            "filter[preReleaseVersion.platform]": "IOS",
            "limit": 200,
            "sort": "-uploadedDate",
        })
        return result.get("data", [])

    def latest_build_upload(self, build_number: str, marketing_version: str | None):
        """Liefert den neuesten Upload mit passender Bundle-/Build-Version."""
        result = self.request("GET", f"/v1/apps/{APP_ID}/buildUploads", params={"limit": 200})
        matches = []
        for item in result.get("data", []):
            attributes = item.get("attributes", {})
            if str(attributes.get("cfBundleVersion")) != build_number:
                continue
            if attributes.get("platform") != "IOS":
                continue
            if marketing_version and attributes.get("cfBundleShortVersionString") != marketing_version:
                continue
            matches.append(item)
        matches.sort(
            key=lambda item: item.get("attributes", {}).get("uploadedDate")
            or item.get("attributes", {}).get("createdDate", ""),
            reverse=True,
        )
        return matches[0] if matches else None

    def group_build_ids(self):
        result = self.request("GET", f"/v1/betaGroups/{GROUP_ID}/builds", params={"limit": 200})
        return {item.get("id") for item in result.get("data", [])}

    def wait_for_group_membership(self, build_id: str) -> None:
        """Nach einem erfolgreichen POST kann die Beziehung kurz verzögert sichtbar sein."""
        deadline = time.monotonic() + 5 * 60
        while time.monotonic() < deadline:
            try:
                if build_id in self.group_build_ids():
                    return
            except ASCError as error:
                if error.status not in TRANSIENT_STATUSES:
                    raise
            except requests.RequestException:
                pass
            time.sleep(20)
        raise RuntimeError(f"Gruppenzuweisung für Build {build_id} ist nach 5 Minuten nicht sichtbar")

    def assign_to_group(self, build_id: str) -> None:
        """Weist die Gruppe zu und wiederholt nur transienten ASC-Zustände.

        Kurz nach VALID kann ASC die Build-Ressource zwar bereits per GET
        liefern, die Relationship aber noch mit 404 beantworten. Nach einem
        erfolgreichen POST wird die Mitgliedschaft zusätzlich abgefragt, statt den
        POST allein als Endbestätigung zu werten.
        """
        path = f"/v1/builds/{build_id}/relationships/betaGroups"
        payload = {"data": [{"type": "betaGroups", "id": GROUP_ID}]}
        for attempt in range(len(RETRY_DELAYS) + 1):
            try:
                if build_id in self.group_build_ids():
                    return
            except ASCError as error:
                if error.status not in TRANSIENT_STATUSES:
                    raise
            except requests.RequestException:
                pass
            try:
                status, _ = self.request_with_status("POST", path, payload)
            except requests.RequestException:
                status = None
            if status is not None and status < 400:
                self.wait_for_group_membership(build_id)
                return
            if status is not None and status not in TRANSIENT_STATUSES:
                raise ASCError(status, "POST", path)
            if attempt == len(RETRY_DELAYS):
                if status is None:
                    raise RuntimeError("ASC ist bei der Gruppenzuweisung nicht erreichbar")
                raise ASCError(status, "POST", path)
            time.sleep(RETRY_DELAYS[attempt])


def wait_for_build(asc: ASC, build_number: str, marketing_version: str | None = None):
    """Wartet auf Upload- und Build-Verarbeitung ohne einen erneuten Upload auszulösen."""
    wait_minutes = float(os.environ.get("ASC_WAIT_MINUTES", "30"))
    poll_seconds = float(os.environ.get("ASC_POLL_SECONDS", "20"))
    deadline = time.monotonic() + wait_minutes * 60
    last_upload_state = "nicht sichtbar"
    last_build_state = "nicht sichtbar"
    while True:
        try:
            upload = asc.latest_build_upload(build_number, marketing_version)
            if upload:
                state = upload.get("attributes", {}).get("state", {})
                last_upload_state = state.get("state", "unbekannt")
                if last_upload_state == "FAILED":
                    codes = [str(item.get("code", "UNKNOWN")) for item in state.get("errors", [])]
                    suffix = f" (Fehlercodes: {', '.join(codes)})" if codes else ""
                    raise RuntimeError(f"ASC-Upload {build_number} ist FAILED{suffix}")
            candidates = asc.builds(build_number)
            if candidates:
                build = candidates[0]
                last_build_state = build.get("attributes", {}).get("processingState", "unbekannt")
                if last_build_state == "VALID":
                    return build
                if last_build_state in {"FAILED", "INVALID"}:
                    raise RuntimeError(f"Build {build_number} ist {last_build_state}")
            else:
                last_build_state = "nicht sichtbar"
        except ASCError as error:
            if error.status not in TRANSIENT_STATUSES:
                raise
            last_upload_state = f"ASC HTTP {error.status}"
            last_build_state = "Abfrage unterbrochen"
        except requests.RequestException:
            last_upload_state = "Netzwerkfehler"
            last_build_state = "Abfrage unterbrochen"
        print(
            f"build {build_number}: upload={last_upload_state}, build={last_build_state}",
            flush=True,
        )
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise RuntimeError(
                f"Build {build_number} wurde nach {wait_minutes:g} Minuten nicht rechtzeitig VALID "
                f"(Upload: {last_upload_state}, Build: {last_build_state})"
            )
        time.sleep(min(poll_seconds, remaining))


def finalize() -> None:
    build_number = project_version()
    marketing_version = project_marketing_version()
    asc = ASC()
    build = wait_for_build(asc, build_number, marketing_version)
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
