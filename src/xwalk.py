"""Mock crosswalks used to turn Synthea clinical data into UM/CM records.

These are demo crosswalks, not a licensed terminology service. They cover the
services and diagnoses that appear in Synthea's output and are typical prior
authorization candidates. Anything not covered is left unmapped and reported in
exceptions.csv.
"""
import re

CPT = "http://www.ama-assn.org/go/cpt"
HCPCS = "https://www.cms.gov/Medicare/Coding/HCPCSReleaseCodeSets"

# (regex on Synthea description, service_category, X12 service type code,
#  procedure code system, procedure code, short display, unit type, recurring,
#  mock unit price in USD used only when Synthea has no cost)
PROCEDURE_RULES = [
    (r"Renal dialysis", "DIALYSIS", "76", CPT, "90935", "Hemodialysis with single evaluation", "VISITS", True, 0),
    (r"[Cc]hemotherapy", "CHEMOTHERAPY", "78", CPT, "96413", "Chemotherapy IV infusion, first hour", "VISITS", True, 0),
    (r"radiation therapy", "RADIATION_THERAPY", "6", CPT, "77412", "Radiation treatment delivery, complex", "VISITS", True, 0),
    (r"Rehabilitation therapy|Physical therapy procedure|Physiotherapy", "PHYSICAL_THERAPY", "PT", CPT, "97110", "Therapeutic exercises", "VISITS", True, 0),
    (r"Pulmonary rehabilitation", "PULMONARY_REHAB", "BF", CPT, "94625", "Outpatient pulmonary rehabilitation", "VISITS", True, 0),
    (r"Sleep apnea assessment", "SLEEP_STUDY", "1", CPT, "95810", "Polysomnography, attended", "UNITS", False, 0),
    (r"^Colonoscopy", "COLONOSCOPY", "1", CPT, "45378", "Colonoscopy, diagnostic", "UNITS", False, 0),
    (r"polypectomy", "COLONOSCOPY", "2", CPT, "45385", "Colonoscopy with lesion removal by snare", "UNITS", False, 0),
    (r"Cesarean section", "MATERNITY", "69", CPT, "59510", "Routine obstetric care including cesarean delivery", "UNITS", False, 0),
    (r"coronary artery bypass", "CARDIAC_SURGERY", "2", CPT, "33533", "Coronary artery bypass, arterial, single", "UNITS", False, 0),
    (r"Transplant of lung", "TRANSPLANT", "70", CPT, "32851", "Lung transplant, single", "UNITS", False, 0),
    (r"stem cell transplant|bone marrow transplant", "TRANSPLANT", "70", CPT, "38241", "Hematopoietic progenitor cell transplant, autologous", "UNITS", False, 0),
]

DEVICE_RULES = [
    (r"^Manual wheelchair", "DME", "12", HCPCS, "K0001", "Standard wheelchair", "UNITS", False, 650),
    (r"Home nebulizer", "DME", "12", HCPCS, "E0570", "Nebulizer with compressor", "UNITS", False, 180),
    (r"positive airway pressure", "DME", "18", HCPCS, "E0601", "CPAP device", "UNITS", False, 900),
    (r"Oxygen concentrator", "DME", "18", HCPCS, "E1390", "Oxygen concentrator", "UNITS", False, 1500),
    (r"Portable oxygen cylinder", "DME", "18", HCPCS, "E0431", "Portable gaseous oxygen system, rental", "UNITS", False, 300),
    (r"Hospital bed", "DME", "18", HCPCS, "E0260", "Hospital bed, semi-electric, with mattress", "UNITS", False, 2200),
]

# Encounter class -> rule. Inpatient detox is split out by description.
ENCOUNTER_RULES = {
    "inpatient_detox": ("SUBSTANCE_USE_INPATIENT", "AI", HCPCS, "H0011", "Acute detoxification, residential inpatient", "DAYS"),
    "inpatient": ("INPATIENT", "48", CPT, "99223", "Initial hospital inpatient care, high", "DAYS"),
    "snf": ("SKILLED_NURSING", "AG", CPT, "99306", "Initial nursing facility care, high", "DAYS"),
    "hospice": ("HOSPICE", "45", HCPCS, "T2042", "Hospice routine home care, per diem", "DAYS"),
    "home": ("HOME_HEALTH", "42", HCPCS, "G0299", "Skilled nursing by RN in home health, 15 min", "VISITS"),
}

# SNOMED description regex -> ICD-10-CM code. First match wins, so specific rules come first.
ICD10_RULES = [
    (r"Chronic kidney disease stage 1\b", "N18.1"), (r"Chronic kidney disease stage 2\b", "N18.2"),
    (r"Chronic kidney disease stage 3\b", "N18.30"), (r"Chronic kidney disease stage 4\b", "N18.4"),
    (r"End-stage renal disease", "N18.6"), (r"Chronic kidney disease", "N18.9"),
    (r"Disorder of kidney due to diabetes mellitus", "E11.22"),
    (r"Microalbuminuria due to type 2 diabetes", "E11.29"), (r"Proteinuria due to type 2 diabetes", "E11.29"),
    (r"Diabetes mellitus type 2", "E11.9"), (r"Prediabetes", "R73.03"), (r"Hyperglycemia", "R73.9"),
    (r"Essential hypertension", "I10"), (r"Hyperlipidemia", "E78.5"), (r"Hypertriglyceridemia", "E78.1"),
    (r"Metabolic syndrome X", "E88.810"),
    (r"Acute ST segment elevation myocardial infarction", "I21.3"), (r"Ischemic heart disease", "I25.9"),
    (r"Coronary heart disease", "I25.10"), (r"History of coronary artery bypass grafting", "Z95.1"),
    (r"[Cc]hronic congestive heart failure|Heart failure", "I50.9"), (r"Atrial fibrillation", "I48.91"),
    (r"Abnormal findings diagnostic imaging heart", "R93.1"),
    (r"Pulmonary emphysema", "J43.9"), (r"Chronic obstructive bronchitis", "J44.9"),
    (r"Childhood asthma|^Asthma", "J45.909"), (r"Sleep apnea", "G47.33"), (r"Sleep disorder", "G47.9"),
    (r"Malignant neoplasm of breast", "C50.919"), (r"Non-small cell .*lung", "C34.90"),
    (r"Malignant tumor of colon", "C18.9"), (r"Multiple myeloma", "C90.00"), (r"Leukemia", "C95.90"),
    (r"Polyp of colon", "K63.5"), (r"Normal pregnancy", "Z34.90"), (r"Pre-eclampsia", "O14.90"),
    (r"Sterilization requested", "Z30.2"), (r"Awaiting transplantation", "Z76.82"),
    (r"Dependent drug abuse", "F19.20"), (r"Overdose", "T50.901A"),
    (r"Major depress", "F32.9"), (r"Alzheimer", "G30.9"), (r"Osteoarthritis of knee", "M17.9"),
    (r"^Osteoporosis", "M81.0"), (r"^Anemia", "D64.9"), (r"Epilepsy|Seizure disorder", "G40.909"),
    (r"Pneumonia", "J18.9"), (r"Sepsis", "A41.9"), (r"Cerebrovascular accident|Stroke", "I63.9"),
    (r"Obesity", "E66.9"), (r"Chronic pain", "G89.29"),
    (r"Acute bacterial sinusitis", "J01.90"), (r"^Sinusitis|Chronic sinusitis", "J32.9"),
    (r"Overlapping malignant neoplasm of colon", "C18.8"), (r"Malignant neoplasm of colon", "C18.9"),
    (r"Acute non-ST segment elevation myocardial infarction", "I21.4"), (r"Appendicitis", "K37"),
    (r"History of aortic valve replacement", "Z95.2"), (r"Recurrent rectal polyp", "K62.1"),
    (r"Tubal pregnancy", "O00.109"), (r"Aortic valve stenosis", "I35.0"), (r"Aortic valve regurgitation", "I35.1"),
    (r"History of artificial joint", "Z96.60"), (r"Osteoarthritis of hip", "M16.9"),
    (r"^Fracture of bone", "T14.8XXA"),
]
_ICD = [(re.compile(p), c) for p, c in ICD10_RULES]


def icd10_for(description):
    if not isinstance(description, str):
        return None
    for rx, code in _ICD:
        if rx.search(description):
            return code
    return None


def match_rule(description, rules):
    if not isinstance(description, str):
        return None
    for rule in rules:
        if re.search(rule[0], description):
            return rule
    return None


DENIAL_REASONS = [
    ("MNC", "Medical necessity criteria not met"),
    ("DOC", "Insufficient clinical documentation"),
    ("OON", "Servicing provider out of network"),
    ("NCB", "Service not a covered benefit"),
]
INPATIENT_DENIAL = ("LOC", "Inpatient level of care not supported, observation appropriate")

# X12 306 action codes used in the PDex reviewAction extension.
X12_ACTION = {"APPROVED": "A1", "PARTIAL": "A2", "DENIED": "A3", "PENDED": "A4", "WITHDRAWN": "C"}

# Fictional UM and CM staff.
STAFF = [
    ("Dana", "Whitfield", "UM_NURSE", "RN", "UM"), ("Marco", "Alvarez", "UM_NURSE", "RN", "UM"),
    ("Priya", "Raman", "UM_NURSE", "RN", "UM"), ("Owen", "Gallagher", "UM_NURSE", "RN", "UM"),
    ("Helen", "Kowalski", "MEDICAL_DIRECTOR", "MD", "UM"), ("Samuel", "Okafor", "MEDICAL_DIRECTOR", "MD", "UM"),
    ("Grace", "Lindqvist", "CARE_MANAGER", "RN", "CM"), ("Tomas", "Herrera", "CARE_MANAGER", "RN", "CM"),
    ("Aisha", "Bello", "CARE_MANAGER", "LCSW", "CM"), ("Ruth", "Nakamura", "CARE_MANAGER", "RN", "CM"),
    ("Ethan", "Brooks", "CARE_MANAGER", "LPC", "CM"),
]
