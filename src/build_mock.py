"""Build the prior authorization mock tables from Synthea CSV output.

Usage:
  uv run src/build_mock.py [--synthea-dir data/synthea/output/csv] [--out-dir data/mock] [--today 2026-12-08]

Writes member, coverage, prior_authorization, decision, eligibility_request and
eligibility_response CSVs (columns from sql/01_schema.sql),
exceptions.csv for source records that could not be mapped, and demo_authorization.json naming
one pended authorization to use as an example. Output is deterministic for a given input.

The utilization management (UM) rules cover candidates, CMS decision clocks, determinations and
the review trail. Detailed working tables are built in memory and reshaped into the six output
tables at the end.
"""
import argparse
import csv
import hashlib
import json
import math
import os
import re
import uuid
from collections import defaultdict
from datetime import datetime, timedelta, timezone

import pandas as pd

import xwalk

NS = uuid.UUID("6f1c2a5e-7d0b-4c1e-9a7f-2b3c4d5e6f70")
SOURCE = "SYNTHEA"
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# Output columns, read from the DDL so the CSVs always match the schema.
TABLE_COLUMNS = {}
with open(os.path.join(ROOT, "sql", "01_schema.sql")) as f:
    _sql = f.read()
for m in re.finditer(r"CREATE TABLE (\w+) \((.*?)\n\);", _sql, re.S):
    cols = []
    for line in m.group(2).split("\n"):
        line = line.split("--")[0].strip()
        if not line or line.upper().startswith("PRIMARY KEY"):
            continue
        for part in re.split(r",(?![^()]*\))", line):
            part = part.strip()
            if part:
                cols.append(part.split()[0])
    TABLE_COLUMNS[m.group(1)] = cols


def uid(*parts):
    return str(uuid.uuid5(NS, "|".join(str(p) for p in parts)))


def h(*parts):
    """Deterministic float in [0, 1)."""
    d = hashlib.sha256("|".join(str(p) for p in parts).encode()).digest()
    return int.from_bytes(d[:8], "big") / 2**64


def pick(seq, *parts):
    return seq[int(h(*parts) * len(seq))]


def fake_npi(*parts):
    """NPI-shaped synthetic identifier with a valid check digit.

    Synthea 4 no longer exports NPIs. Real NPIs start with 1 or 2, so a leading 9 can never
    collide with a real provider.
    """
    base = "9" + f"{int(h('npi', *parts) * 10**8):08d}"
    digits = [int(c) for c in "80840" + base]
    total = 0
    for i, dgt in enumerate(reversed(digits)):
        if i % 2 == 0:
            dgt *= 2
            dgt = dgt - 9 if dgt > 9 else dgt
        total += dgt
    return base + str((10 - total % 10) % 10)


def clean_name(s):
    return re.sub(r"\d+", "", s).strip() if isinstance(s, str) else None


def ts(s):
    if not isinstance(s, str) or not s:
        return None
    return datetime.fromisoformat(s.replace("Z", "+00:00")) if "T" in s else datetime.fromisoformat(s).replace(tzinfo=timezone.utc)


def iso(d):
    return d.strftime("%Y-%m-%dT%H:%M:%SZ") if d else None


def day(d):
    return d.strftime("%Y-%m-%d") if d else None


def business_hour(d, *seed):
    return d.replace(hour=8 + int(h("hr", *seed) * 9), minute=int(h("mi", *seed) * 60), second=0)


class Builder:
    def __init__(self, src, tenant, since, today, pend_days=45, pend_rate=1.0):
        self.src = src
        self.pend_days = pend_days
        self.pend_rate = pend_rate
        self.tenant = tenant
        self.since = since
        self.today = today
        self.tables = defaultdict(list)  # working tables, reshaped by reshape()
        self.out = {t: [] for t in TABLE_COLUMNS}
        self.exceptions = []

    def read(self, name):
        return pd.read_csv(f"{self.src}/{name}.csv", dtype=str, keep_default_na=False)

    def envelope(self, table, pk, created=None, updated=None, seq=""):
        return dict(
            tenant_id=self.tenant,
            tracer_id=uid("tracer", table, pk, seq),
            source_system=SOURCE,
            created_ts=iso(created or self.today),
            updated_ts=iso(updated or created or self.today),
        )

    def add(self, table, row, created=None, updated=None):
        pk = next(iter(row.values()))
        row.update(self.envelope(table, pk, created, updated, row.get("seq", "")))
        self.tables[table].append(row)

    def exception(self, table, source_id, field, value, reason):
        self.exceptions.append(dict(table=table, source_id=source_id, field=field, value=value, reason=reason))

    # ------------------------------------------------------------------ parties
    def parties(self):
        payers = self.read("payers")
        self.lob = {}
        for p in payers.itertuples():
            if p.NAME == "NO_INSURANCE":
                self.no_insurance = p.Id
                continue
            lob = {"Medicare": "MEDICARE", "Medicaid": "MEDICAID", "Dual Eligible": "DUAL"}.get(p.NAME, "COMMERCIAL")
            self.lob[p.Id] = lob
            self.add("payer", dict(payer_id=p.Id, payer_name=p.NAME, line_of_business=lob, ownership=p.OWNERSHIP))

        orgs = self.read("organizations")
        for o in orgs.itertuples():
            n = o.NAME.lower()
            ftype = "HOSPITAL" if ("hospital" in n or "medical center" in n) else "URGENT_CARE" if "urgent" in n else "CLINIC"
            self.add("facility", dict(facility_id=o.Id, npi=fake_npi("org", o.Id), facility_name=o.NAME, facility_type=ftype,
                                      address_line=o.ADDRESS, city=o.CITY, state=o.STATE, zip=o.ZIP,
                                      phone=o.PHONE.split(" Or ")[0]))
        provs = self.read("providers")
        for p in provs.itertuples():
            parts = clean_name(p.NAME).split()
            self.add("provider", dict(provider_id=p.Id, npi=fake_npi("prov", p.Id), first_name=parts[0], last_name=" ".join(parts[1:]),
                                      gender=p.GENDER, specialty=p.SPECIALITY.title(), facility_id=p.ORGANIZATION))
        self.staff = {"UM_NURSE": [], "MEDICAL_DIRECTOR": [], "CARE_MANAGER": []}
        for first, last, role, cred, team in xwalk.STAFF:
            sid = uid("staff", first, last)
            self.staff[role].append(sid)
            self.add("staff", dict(staff_id=sid, first_name=first, last_name=last, role=role, credential=cred, team=team))

    # ------------------------------------------------------------------ members
    def members(self):
        pts = self.read("patients")
        self.member_ids = set()
        for i, p in enumerate(pts.sort_values("Id").itertuples()):
            self.member_ids.add(p.Id)
            self.add("member", dict(
                member_id=p.Id, member_number=f"M{100000000 + int(h('mbr', p.Id) * 899999999):09d}",
                first_name=clean_name(p.FIRST), middle_name=clean_name(p.MIDDLE), last_name=clean_name(p.LAST),
                birth_date=p.BIRTHDATE, death_date=p.DEATHDATE or None, gender=p.GENDER, race=p.RACE,
                ethnicity=p.ETHNICITY, marital_status=p.MARITAL or None, address_line=p.ADDRESS, city=p.CITY,
                state=p.STATE, zip=p.ZIP, county=p.COUNTY, preferred_language="en"))

        # Coverage: merge contiguous Synthea payer transitions into eligibility spans.
        pt = self.read("payer_transitions")
        pt = pt[pt.PAYER != self.no_insurance].sort_values(["PATIENT", "START_DATE"])
        self.coverage = {}  # member -> list of (start, end, payer, coverage_id)
        spans = []
        for r in pt.itertuples():
            start, end = ts(r.START_DATE), ts(r.END_DATE) if r.END_DATE else None
            if spans and spans[-1]["member"] == r.PATIENT and spans[-1]["payer"] == r.PAYER \
                    and spans[-1]["sub"] == r.MEMBERID and spans[-1]["end"] and start - spans[-1]["end"] <= timedelta(days=2):
                spans[-1]["end"] = end
                continue
            spans.append(dict(member=r.PATIENT, payer=r.PAYER, sub=r.MEMBERID, start=start, end=end,
                              rel={"Guardian": "CHILD", "Spouse": "SPOUSE", "Self": "SELF"}.get(r.PLAN_OWNERSHIP, "OTHER"),
                              owner=clean_name(r.OWNER_NAME)))
        history_start = self.since - timedelta(days=3 * 365)
        for s in spans:
            if s["end"] and s["end"] < history_start:
                continue  # keep recent eligibility only
            cid = uid("coverage", s["member"], s["payer"], day(s["start"]))
            end = s["end"]
            if end and end >= self.today:
                end = None
            self.coverage.setdefault(s["member"], []).append((s["start"], end, s["payer"], cid))
            self.add("member_coverage", dict(
                coverage_id=cid, member_id=s["member"], payer_id=s["payer"], subscriber_id=s["sub"],
                relationship=s["rel"], plan_owner_name=s["owner"], start_date=day(s["start"]), end_date=day(end),
                coverage_status="ACTIVE" if end is None else "TERMED"), created=s["start"])

        # Problem list: disorders only, deduplicated.
        cond = self.read("conditions")
        cond = cond[cond.DESCRIPTION.str.contains(r"\((?:disorder|disease)\)")]
        cond = cond.drop_duplicates(["PATIENT", "CODE", "START"])
        self.conditions = {}
        for c in cond.itertuples():
            icd = xwalk.icd10_for(c.DESCRIPTION)
            cid = uid("condition", c.PATIENT, c.CODE, c.START)
            self.conditions.setdefault(c.PATIENT, []).append((c.START, c.STOP, c.CODE, c.DESCRIPTION, icd))
            self.add("member_condition", dict(
                condition_id=cid, member_id=c.PATIENT, code_system="SNOMED-CT", code=c.CODE,
                description=c.DESCRIPTION, icd10_code=icd, onset_date=c.START, abatement_date=c.STOP or None,
                clinical_status="RESOLVED" if c.STOP else "ACTIVE"), created=ts(c.START))

    def coverage_for(self, member, payer, when):
        best = None
        for start, end, p, cid in self.coverage.get(member, []):
            if p != payer:
                continue
            if start <= when and (end is None or when <= end + timedelta(days=1)):
                return cid
            best = best or cid
        return best

    def active_dx(self, member, when, limit=3):
        active = [(code, desc, icd) for start, stop, code, desc, icd in self.conditions.get(member, [])
                  if start <= day(when) and (not stop or stop >= day(when))]
        mapped = [d for d in active if d[2]]
        return (mapped or active)[-limit:]

    # ------------------------------------------------------------------ UM
    def um(self):
        enc = self.read("encounters")
        enc = enc[enc.PAYER != self.no_insurance]
        self.enc = enc.set_index("Id")
        window = (enc.START >= day(self.since)) & (enc.START <= iso(self.today))
        er = enc[enc.ENCOUNTERCLASS == "emergency"][["PATIENT", "START"]]
        er_by_member = er.groupby("PATIENT").START.apply(list).to_dict()

        candidates = []  # dicts describing one request with one service line
        # Inpatient and post-acute stays.
        for e in enc[window & enc.ENCOUNTERCLASS.isin(["inpatient", "snf", "hospice", "home"])].itertuples():
            key = "inpatient_detox" if (e.ENCOUNTERCLASS == "inpatient" and "detox" in e.DESCRIPTION) else e.ENCOUNTERCLASS
            cat, stc, system, code, disp, unit = xwalk.ENCOUNTER_RULES[key]
            start, stop = ts(e.START), ts(e.STOP)
            days = max(1, math.ceil((stop - start).total_seconds() / 86400))
            urgent = e.ENCOUNTERCLASS == "inpatient" and any(
                timedelta(0) <= start - ts(x) <= timedelta(days=1) for x in er_by_member.get(e.PATIENT, []))
            candidates.append(dict(
                member=e.PATIENT, encounter=e.Id, payer=e.PAYER, provider=e.PROVIDER, facility=e.ORGANIZATION,
                request_type="INPATIENT" if e.ENCOUNTERCLASS == "inpatient" else "POST_ACUTE",
                urgent=urgent, start=start, stop=stop, units=days if unit == "DAYS" else 1,
                cat=cat, stc=stc, system=system, code=code, disp=disp, unit=unit,
                src_code=e.CODE, src_desc=e.DESCRIPTION, amount=float(e.TOTAL_CLAIM_COST or 0),
                reason=(e.REASONCODE, e.REASONDESCRIPTION)))

        # Outpatient procedures: recurring therapies grouped per member, service and quarter.
        proc = self.read("procedures")
        proc = proc[(proc.START >= day(self.since)) & (proc.START <= iso(self.today)) & proc.ENCOUNTER.isin(enc.Id)]
        groups = {}
        for p in proc.itertuples():
            rule = xwalk.match_rule(p.DESCRIPTION, xwalk.PROCEDURE_RULES)
            if not rule:
                continue
            e = self.enc.loc[p.ENCOUNTER]
            if e.ENCOUNTERCLASS in ("inpatient", "emergency"):
                continue  # covered by the inpatient authorization
            start = ts(p.START)
            key = (p.PATIENT, rule[4], f"{start.year}Q{(start.month - 1) // 3 + 1}") if rule[7] else (p.PATIENT, rule[4], p.ENCOUNTER, p.START)
            g = groups.setdefault(key, dict(rule=rule, rows=[], enc=p.ENCOUNTER, e=e))
            g["rows"].append(p)
        for key, g in groups.items():
            rule, rows, e = g["rule"], g["rows"], g["e"]
            starts = sorted(ts(r.START) for r in rows)
            r0 = rows[0]
            candidates.append(dict(
                member=r0.PATIENT, encounter=g["enc"], payer=e.PAYER, provider=e.PROVIDER, facility=e.ORGANIZATION,
                request_type="OUTPATIENT", urgent=False, start=starts[0], stop=starts[-1], units=len(rows),
                cat=rule[1], stc=rule[2], system=rule[3], code=rule[4], disp=rule[5], unit=rule[6],
                src_code=r0.CODE, src_desc=r0.DESCRIPTION, amount=sum(float(r.BASE_COST or 0) for r in rows),
                reason=(r0.REASONCODE, r0.REASONDESCRIPTION)))

        # Durable medical equipment.
        dev = self.read("devices")
        dev = dev[(dev.START >= day(self.since)) & (dev.START <= iso(self.today)) & dev.ENCOUNTER.isin(enc.Id)]
        for d in dev.drop_duplicates(["PATIENT", "CODE", "START"]).itertuples():
            rule = xwalk.match_rule(d.DESCRIPTION, xwalk.DEVICE_RULES)
            if not rule:
                continue
            e = self.enc.loc[d.ENCOUNTER]
            candidates.append(dict(
                member=d.PATIENT, encounter=d.ENCOUNTER, payer=e.PAYER, provider=e.PROVIDER, facility=e.ORGANIZATION,
                request_type="DME", urgent=False, start=ts(d.START), stop=ts(d.START), units=1,
                cat=rule[1], stc=rule[2], system=rule[3], code=rule[4], disp=rule[5], unit=rule[6],
                src_code=d.CODE, src_desc=d.DESCRIPTION, amount=float(rule[8]),
                reason=(e.REASONCODE, e.REASONDESCRIPTION)))

        candidates.sort(key=lambda c: (c["start"], c["member"], c["code"]))
        self.requests = []
        for seq, c in enumerate(candidates, start=1):
            self.make_request(seq, c)

    def make_request(self, seq, c):
        rid = uid("um_request", c["member"], c["encounter"], c["code"], iso(c["start"]))
        cov = self.coverage_for(c["member"], c["payer"], c["start"])
        if cov is None:
            # A prior authorization without coverage can't be published (EOB.insurance is required),
            # so it goes to the exception list instead of the tables.
            self.exception("prior_authorization", rid, "coverage_id", c["payer"], "No eligibility span for payer on service date, request excluded")
            return
        # Timing: urgent inpatient is notified after admission; everything else is requested ahead.
        if c["request_type"] == "INPATIENT" and c["urgent"]:
            review_type, priority = "CONCURRENT", "EXPEDITED"
            received = c["start"] + timedelta(hours=2 + h("rcv", rid) * 18)
        else:
            review_type = "PROSPECTIVE"
            expedited = h("pri", rid) < (0.3 if c["request_type"] == "POST_ACUTE" else 0.12)
            priority = "EXPEDITED" if expedited else "STANDARD"
            lead = 1 + h("lead", rid) * (3 if expedited else 18)
            received = business_hour(c["start"] - timedelta(days=lead), rid)
        limit = timedelta(hours=72) if priority == "EXPEDITED" else timedelta(days=7)
        due = received + limit

        # Determination.
        r = h("det", rid)
        if c["request_type"] in ("INPATIENT", "POST_ACUTE"):
            det = "APPROVED" if r < 0.86 else "PARTIAL" if r < 0.94 else "DENIED"
        else:
            det = "APPROVED" if r < 0.78 else "PARTIAL" if r < 0.84 else "DENIED" if r < 0.94 else "WITHDRAWN"
        turnaround = limit * (0.05 + h("tat", rid) * 0.85)
        if h("late", rid) < 0.03:
            turnaround = limit * (1.1 + h("tat2", rid) * 0.4)  # a few late decisions for the compliance metric
        decision = received + turnaround
        if decision > self.today or (self.today - received <= timedelta(days=self.pend_days)
                                     and h("pend", rid) < self.pend_rate):
            det, decision = "PENDED", None  # in-flight requests
        if c["unit"] == "DAYS" and det == "PARTIAL" and c["units"] < 4:
            det = "APPROVED"

        req_units = c["units"]
        if det == "APPROVED":
            appr = req_units
        elif det == "PARTIAL":
            appr = min(3, req_units - 1) if c["unit"] == "DAYS" else max(1, math.floor(req_units * (0.4 + h("pu", rid) * 0.4)))
            appr = max(1, min(appr, req_units - 1)) if req_units > 1 else 1
        else:
            appr = 0 if det in ("DENIED", "WITHDRAWN") else None
        denial = None
        if det in ("DENIED", "PARTIAL"):
            denial = xwalk.INPATIENT_DENIAL if c["request_type"] == "INPATIENT" else pick(xwalk.DENIAL_REASONS, "den", rid)

        # Diagnoses: encounter or procedure reason first, then active problems.
        dx = []
        if c["reason"][0]:
            icd = xwalk.icd10_for(c["reason"][1])
            if c["reason"][1].endswith(("(disorder)", "(disease)", "(situation)")) or icd:
                dx.append((c["reason"][0], c["reason"][1], icd))
        for code, desc, icd in self.active_dx(c["member"], c["start"]):
            if all(code != d[0] for d in dx):
                dx.append((code, desc, icd))
        dx = dx[:4]
        if not dx:
            self.exception("um_request", rid, "primary_dx", c["reason"][1], "No diagnosis available for request")
        for d in dx:
            if not d[2]:
                self.exception("um_request_diagnosis", rid, "icd10_code", f"{d[0]} {d[1]}", "No ICD-10-CM crosswalk")

        auth = f"UM{c['start'].strftime('%y')}{seq:07d}"
        created = received
        updated = decision or received
        self.add("um_request", dict(
            request_id=rid, auth_number=auth, member_id=c["member"], coverage_id=cov, payer_id=c["payer"],
            request_type=c["request_type"], review_type=review_type, priority=priority,
            requesting_provider_id=c["provider"], servicing_facility_id=c["facility"],
            received_ts=iso(received), due_ts=iso(due), decision_ts=iso(decision),
            request_status="OPEN" if det == "PENDED" else "CLOSED", determination=det,
            primary_dx_code=dx[0][0] if dx else None, primary_dx_desc=dx[0][1] if dx else None,
            primary_dx_icd10=dx[0][2] if dx else None, source_encounter_id=c["encounter"]),
            created=created, updated=updated)
        for i, d in enumerate(dx, start=1):
            self.add("um_request_diagnosis", dict(request_id=rid, seq=i, code_system="SNOMED-CT", code=d[0],
                                                  description=d[1], icd10_code=d[2]), created=created)
        self.add("um_service_line", dict(
            service_line_id=uid("um_line", rid, 1), request_id=rid, line_number=1, service_category=c["cat"],
            x12_service_type=c["stc"], source_code_system="SNOMED-CT", source_code=c["src_code"],
            source_description=c["src_desc"], proc_code_system="CPT" if c["system"] == xwalk.CPT else "HCPCS",
            proc_code=c["code"], proc_display=c["disp"], unit_type=c["unit"], requested_units=req_units,
            approved_units=appr, submitted_amount=round(c["amount"], 2), service_from_date=day(c["start"]),
            service_to_date=day(c["stop"]), line_status=det, x12_action_code=xwalk.X12_ACTION[det],
            denial_reason_code=denial[0] if denial else None, denial_reason_desc=denial[1] if denial else None),
            created=created, updated=updated)

        # Review trail.
        nurse = pick(self.staff["UM_NURSE"], "nurse", rid)
        md = pick(self.staff["MEDICAL_DIRECTOR"], "md", rid)
        steps = [("INTAKE", nurse, received, received + timedelta(minutes=20), "COMPLETE", "Request received and eligibility verified")]
        t = received + timedelta(minutes=20)
        if det == "PENDED":
            steps.append(("CLINICAL", nurse, t, None, "IN_PROGRESS", "Awaiting clinical documentation"))
        elif det == "WITHDRAWN":
            steps.append(("CLINICAL", nurse, t, decision, "WITHDRAWN", "Provider withdrew the request"))
        else:
            meets = det == "APPROVED"
            nurse_done = t + (decision - t) * (0.6 if not meets else 1.0)
            steps.append(("CLINICAL", nurse, t, nurse_done, "MEETS_CRITERIA" if meets else "REFER_TO_PHYSICIAN",
                          "Criteria met" if meets else "Criteria not fully met, referred for physician review"))
            if not meets:
                steps.append(("PHYSICIAN", md, nurse_done, decision, det,
                              f"{det.title()}: {denial[1]}" if denial else det.title()))
                if h("p2p", rid) < 0.2:
                    steps.append(("PEER_TO_PEER", md, decision + timedelta(days=1), decision + timedelta(days=2),
                                  "DETERMINATION_UPHELD", "Peer-to-peer held with requesting provider"))
        for i, (rtype, who, start, end, outcome, note) in enumerate(steps, start=1):
            if end and end > self.today:
                end = None
            if start > self.today:
                continue
            self.add("um_review", dict(
                review_id=uid("um_review", rid, i), request_id=rid, seq=i, review_type=rtype, reviewer_staff_id=who,
                started_ts=iso(start), completed_ts=iso(end),
                criteria_source="Mock criteria set" if rtype in ("CLINICAL", "PHYSICIAN") else None,
                outcome=outcome, note=note), created=start, updated=end or start)
        self.requests.append(dict(id=rid, member=c["member"], payer=c["payer"], type=c["request_type"], det=det,
                                  stop=c["stop"], provider=c["provider"], decision=decision))


    # ------------------------------------------------------------------ reshape to the six tables
    def reshape(self):
        payers = {p["payer_id"]: p for p in self.tables["payer"]}
        facilities = {f["facility_id"]: f for f in self.tables["facility"]}
        providers = {p["provider_id"]: p for p in self.tables["provider"]}
        staff = {s["staff_id"]: s for s in self.tables["staff"]}
        coverages = {c["coverage_id"]: c for c in self.tables["member_coverage"]}
        lines = {l["request_id"]: l for l in self.tables["um_service_line"]}
        reviews = defaultdict(list)
        for r in self.tables["um_review"]:
            reviews[r["request_id"]].append(r)

        # coverage: one row per eligibility span, with the working row's lineage envelope.
        for c in self.tables["member_coverage"]:
            p = payers[c["payer_id"]]
            self.out["coverage"].append(dict(
                coverage_id=c["coverage_id"], member_id=c["member_id"], payer_id=c["payer_id"],
                payer_name=p["payer_name"], line_of_business=p["line_of_business"],
                subscriber_id=c["subscriber_id"], subscriber_relationship=c["relationship"],
                policy_holder_name=c["plan_owner_name"], coverage_start=c["start_date"], coverage_end=c["end_date"],
                coverage_status=c["coverage_status"],
                **{k: c[k] for k in ("tenant_id", "tracer_id", "source_system", "created_ts", "updated_ts")}))

        for m in self.tables["member"]:
            self.out["member"].append({k: m[k] for k in TABLE_COLUMNS["member"] if k in m})

        # prior_authorization, decision and the intake eligibility check: one each per um_request.
        for r in self.tables["um_request"]:
            rid, l = r["request_id"], lines[r["request_id"]]
            prov = providers.get(r["requesting_provider_id"]) or {}
            fac = facilities.get(r["servicing_facility_id"]) or {}
            pa = dict(
                authorization_id=rid, auth_number=r["auth_number"], member_id=r["member_id"],
                coverage_id=r["coverage_id"], payer_id=r["payer_id"],
                request_type=r["request_type"], review_type=r["review_type"], priority=r["priority"],
                requesting_provider_id=r["requesting_provider_id"], requesting_provider_npi=prov.get("npi"),
                requesting_provider_name=" ".join(x for x in (prov.get("first_name"), prov.get("last_name")) if x) or None,
                servicing_facility_id=r["servicing_facility_id"], servicing_facility_npi=fac.get("npi"),
                servicing_facility_name=fac.get("facility_name"),
                service_category=l["service_category"], x12_service_type=l["x12_service_type"],
                service_code_system=l["proc_code_system"], service_code=l["proc_code"], service_display=l["proc_display"],
                service_description=l["source_description"], unit_type=l["unit_type"],
                requested_units=l["requested_units"], submitted_amount=l["submitted_amount"],
                service_from_date=l["service_from_date"], service_to_date=l["service_to_date"],
                primary_dx_code=r["primary_dx_code"], primary_dx_desc=r["primary_dx_desc"],
                primary_dx_icd10=r["primary_dx_icd10"], received_ts=r["received_ts"], due_ts=r["due_ts"],
                request_status=r["request_status"])
            # Same tracer as um_request, so lineage ids are stable.
            pa.update({k: r[k] for k in ("tenant_id", "tracer_id", "source_system", "created_ts", "updated_ts")})
            self.out["prior_authorization"].append(pa)
            self.eligibility(pa, coverages[r["coverage_id"]])

            det, appr = r["determination"], l["approved_units"]
            start = ts(l["service_from_date"])
            if det == "APPROVED":
                appr_from, appr_to = l["service_from_date"], l["service_to_date"]
            elif det == "PARTIAL":
                appr_from = l["service_from_date"]
                appr_to = day(start + timedelta(days=appr - 1)) if l["unit_type"] == "DAYS" else l["service_to_date"]
            else:
                appr_from = appr_to = None
            trail = sorted(reviews[rid], key=lambda x: x["seq"])
            last = trail[-1] if trail else None
            reviewer = staff.get(last["reviewer_staff_id"]) if last else None
            did = uid("decision", rid)
            d = dict(
                decision_id=did, authorization_id=rid, member_id=r["member_id"], determination=det, x12_action_code=l["x12_action_code"],
                approved_units=appr, approved_from_date=appr_from, approved_to_date=appr_to,
                denial_reason_code=l["denial_reason_code"], denial_reason_desc=l["denial_reason_desc"],
                reviewer_role=reviewer["role"] if reviewer else None,
                reviewer_name=f"{reviewer['first_name']} {reviewer['last_name']}, {reviewer['credential']}" if reviewer else None,
                peer_to_peer=any(x["review_type"] == "PEER_TO_PEER" for x in trail), decision_ts=r["decision_ts"])
            d.update(self.envelope("decision", did, ts(r["created_ts"]), ts(r["updated_ts"])))
            self.out["decision"].append(d)

    def eligibility(self, pa, cov):
        """Eligibility check made at intake (the INTAKE step: "Request received and
        eligibility verified"). In force when the coverage span covers the first service date;
        coverage_for() can fall back to a span that doesn't, and those come back not in force."""
        rid = pa["authorization_id"]
        requested = ts(pa["received_ts"]) + timedelta(minutes=1 + h("elig", rid) * 14)
        responded = requested + timedelta(seconds=2 + int(h("elig_rsp", rid) * 28))
        service = ts(pa["service_from_date"])
        start, end = ts(cov["start_date"]), ts(cov["end_date"])
        inforce = start <= service and (end is None or service <= end + timedelta(days=1))
        qid, sid = uid("eligibility_request", rid), uid("eligibility_response", rid)
        q = dict(
            eligibility_request_id=qid, authorization_id=rid, member_id=pa["member_id"],
            coverage_id=pa["coverage_id"], payer_id=pa["payer_id"], purpose="AUTH_REQUIREMENTS",
            request_status="ACTIVE", requesting_provider_id=pa["requesting_provider_id"],
            requesting_provider_npi=pa["requesting_provider_npi"], x12_service_type=pa["x12_service_type"],
            service_code_system=pa["service_code_system"], service_code=pa["service_code"],
            primary_dx_icd10=pa["primary_dx_icd10"], serviced_date=pa["service_from_date"],
            requested_ts=iso(requested))
        q.update(self.envelope("eligibility_request", qid, requested, requested))
        self.out["eligibility_request"].append(q)
        r = dict(
            eligibility_response_id=sid, eligibility_request_id=qid, member_id=pa["member_id"],
            coverage_id=pa["coverage_id"], outcome="COMPLETE",
            disposition="Coverage in force; prior authorization required" if inforce
            else "Coverage not in force on the service date",
            inforce=inforce, benefit_start=cov["start_date"], benefit_end=cov["end_date"],
            authorization_required=True, responded_ts=iso(responded))
        r.update(self.envelope("eligibility_response", sid, responded, responded))
        self.out["eligibility_response"].append(r)

    def demo_authorization(self):
        """The example pended authorization: earliest-received OPEN outpatient
        request with an ICD-10 diagnosis, falling back to any OPEN request."""
        open_pa = sorted((p for p in self.out["prior_authorization"] if p["request_status"] == "OPEN"),
                         key=lambda p: (p["received_ts"], p["auth_number"]))
        preferred = [p for p in open_pa if p["request_type"] == "OUTPATIENT" and p["primary_dx_icd10"]]
        if not open_pa:
            raise SystemExit("No OPEN prior authorization to use as the example; check --today against the Synthea end date")
        pa = (preferred or open_pa)[0]
        m = next(x for x in self.out["member"] if x["member_id"] == pa["member_id"])
        d = next(x for x in self.out["decision"] if x["authorization_id"] == pa["authorization_id"])
        c = next(x for x in self.out["coverage"] if x["coverage_id"] == pa["coverage_id"])
        q = next(x for x in self.out["eligibility_request"] if x["authorization_id"] == pa["authorization_id"])
        e = next(x for x in self.out["eligibility_response"] if x["eligibility_request_id"] == q["eligibility_request_id"])
        return dict(
            auth_number=pa["auth_number"], authorization_id=pa["authorization_id"], decision_id=d["decision_id"],
            member_id=m["member_id"], member_number=m["member_number"], member_name=f"{m['first_name']} {m['last_name']}",
            coverage_id=c["coverage_id"], payer_name=c["payer_name"], line_of_business=c["line_of_business"],
            eligibility_request_id=q["eligibility_request_id"], eligibility_response_id=e["eligibility_response_id"],
            inforce=e["inforce"], service=f"{pa['service_code_system']} {pa['service_code']} {pa['service_display']}",
            diagnosis=f"{pa['primary_dx_icd10']} {pa['primary_dx_desc']}", requested_units=pa["requested_units"],
            unit_type=pa["unit_type"], received_ts=pa["received_ts"], due_ts=pa["due_ts"],
            determination=d["determination"], tracer_id=pa["tracer_id"], decision_tracer_id=d["tracer_id"])

    def write(self, out):
        os.makedirs(out, exist_ok=True)
        for t, rows in self.out.items():
            cols = TABLE_COLUMNS[t]
            with open(f"{out}/{t}.csv", "w", newline="") as f:
                w = csv.DictWriter(f, fieldnames=cols, extrasaction="raise")
                w.writeheader()
                for r in rows:
                    w.writerow({k: ("" if r.get(k) is None else r.get(k)) for k in cols})
        with open(f"{out}/exceptions.csv", "w", newline="") as f:
            w = csv.DictWriter(f, fieldnames=["table", "source_id", "field", "value", "reason"])
            w.writeheader()
            rename = {"um_request": "prior_authorization", "um_request_diagnosis": "prior_authorization",
                      "member_condition": "member"}
            w.writerows(dict(e, table=rename.get(e["table"], e["table"])) for e in self.exceptions)
        demo = self.demo_authorization()
        with open(f"{out}/demo_authorization.json", "w") as f:
            json.dump(demo, f, indent=2)
            f.write("\n")
        return demo


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--synthea-dir", default=os.path.join(ROOT, "data", "synthea", "output", "csv"))
    ap.add_argument("--out-dir", default=os.path.join(ROOT, "data", "mock"))
    ap.add_argument("--tenant", default="tenant-demo-01")
    ap.add_argument("--since", default="2023-01-01", help="first service date included in UM history")
    ap.add_argument("--today", default="2026-12-08", help="as-of date, keep in step with the Synthea end date")
    ap.add_argument("--pend-days", type=int, default=45,
                    help="requests received this many days before --today can still be in review")
    ap.add_argument("--pend-rate", type=float, default=1.0,
                    help="share of those requests left PENDED")
    a = ap.parse_args()
    today = datetime.fromisoformat(a.today).replace(tzinfo=timezone.utc)
    since = datetime.fromisoformat(a.since).replace(tzinfo=timezone.utc)
    b = Builder(a.synthea_dir, a.tenant, since, today, a.pend_days, a.pend_rate)
    b.parties()
    b.members()
    b.um()
    b.reshape()
    demo = b.write(a.out_dir)
    for t, rows in b.out.items():
        print(f"{t:22s} {len(rows):7d}")
    print(f"{'exceptions':22s} {len(b.exceptions):7d}")
    dets = defaultdict(int)
    for d in b.out["decision"]:
        dets[d["determination"]] += 1
    print("determinations         " + ", ".join(f"{k} {v}" for k, v in sorted(dets.items())))
    print(f"demo authorization     {demo['auth_number']} ({demo['service']}, {demo['determination']})")


if __name__ == "__main__":
    main()
