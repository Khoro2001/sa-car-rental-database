"""Generate the Power BI Project (PBIP) for the Car-Rental Operations Database report.

Report-as-code: this script writes the semantic model (TMDL) and the report
(PBIR JSON) so the whole Power BI report lives in Git as readable text.

"""
from __future__ import annotations

import json
import shutil
import uuid
from pathlib import Path

NAME = "CarRentalDatabase"
ROOT = Path(__file__).resolve().parent
REPORT = ROOT / f"{NAME}.Report"
MODEL = ROOT / f"{NAME}.SemanticModel"
RAW = "https://raw.githubusercontent.com/Khoro2001/sa-car-rental-database/main/data/reports/"
S = "https://developer.microsoft.com/json-schemas/fabric"
NS = uuid.UUID("9a8b7c6d-1e2f-4a3b-8c9d-0e1f2a3b4c5d")


def gid(*parts: str) -> str:
    """Stable GUID so regenerating the project produces no noise in Git diffs."""
    return str(uuid.uuid5(NS, "/".join(parts)))


def write(path: Path, content) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    if not isinstance(content, str):
        content = json.dumps(content, indent=2, ensure_ascii=False)
    path.write_text(content + "\n", encoding="utf-8", newline="\n")


# ---------------------------------------------------------------------------
# Semantic model (TMDL)
# ---------------------------------------------------------------------------
TABLES = {
    "reservation_facts": [("reservation_id", "int64"), ("reference", "string"), ("status", "string"),
                          ("booked_category", "string"), ("driven_category", "string"), ("was_upgraded", "boolean"),
                          ("pickup_branch", "string"), ("return_branch", "string"), ("is_one_way", "boolean"),
                          ("customer_id", "int64"), ("loyalty_tier", "string"), ("home_province", "string"),
                          ("booked_on", "dateTime"), ("pickup_date", "dateTime"), ("pickup_month", "dateTime"),
                          ("booked_days", "int64"), ("lead_time_days", "double"), ("extras", "int64"), ("km_driven", "int64"),
                          ("hours_late", "double"), ("had_damage", "boolean"), ("quoted_total", "double"), ("revenue", "double"),
                          ("revenue_base", "double"), ("revenue_extras", "double"), ("revenue_fees", "double")],
    "monthly_revenue": [("month", "dateTime"), ("branch", "string"), ("charge_type", "string"), ("reservations", "int64"),
                        ("revenue", "double")],
    "monthly_utilisation": [("month", "dateTime"), ("category_code", "string"), ("fleet_days", "double"),
                            ("rented_days", "double"), ("utilisation_pct", "double")],
    "lost_demand": [("month", "dateTime"), ("branch", "string"), ("category_code", "string"), ("reason_code", "string"),
                    ("requests", "int64"), ("estimated_revenue", "double")],
    "branch_flows": [("from_branch", "string"), ("to_branch", "string"), ("rentals", "int64")],
    "fleet_status": [("vehicle_id", "int64"), ("registration", "string"), ("make", "string"), ("model", "string"),
                     ("category_code", "string"), ("current_branch", "string"), ("status", "string"), ("model_year", "int64"),
                     ("acquired_on", "dateTime"), ("odometer_km", "int64"), ("km_to_next_service", "int64"),
                     ("rentals", "int64"), ("maintenance_cost", "double")],
    "customer_value": [("customer_id", "int64"), ("loyalty_tier", "string"), ("home_province", "string"), ("age_band", "string"),
                       ("rentals", "int64"), ("revenue", "double"), ("first_rental", "dateTime"), ("last_rental", "dateTime"),
                       ("segment", "string")],
}
PATHS = {t: f"{t}.csv" for t in TABLES}
M_TYPES = {"string": "type text", "int64": "Int64.Type", "double": "type number", "dateTime": "type date",
           "boolean": "type logical"}
FORMATS = {c: "#,0" for c in ("revenue", "revenue_base", "revenue_extras", "revenue_fees", "quoted_total", "estimated_revenue",
                              "maintenance_cost", "odometer_km", "km_to_next_service")} | {
           "month": "yyyy-mm", "pickup_month": "yyyy-mm", "pickup_date": "yyyy-mm-dd", "booked_on": "yyyy-mm-dd"}
SORT_BY = {}
RF, REV, UT, LD, FL, FS, CV = ("reservation_facts", "monthly_revenue", "monthly_utilisation", "lost_demand",
                               "branch_flows", "fleet_status", "customer_value")
done = 'reservation_facts[status] = "completed"'
MEASURES = {
    RF: [
        ("Revenue", "SUM ( reservation_facts[revenue] )", "R #,0"),
        ("Completed Rentals", f"CALCULATE ( COUNTROWS ( reservation_facts ), {done} )", "#,0"),
        ("Revenue per Rental", f"DIVIDE ( CALCULATE ( [Revenue], {done} ), [Completed Rentals] )", "R #,0"),
        ("Avg Rental Days", f"CALCULATE ( AVERAGE ( reservation_facts[booked_days] ), {done} )", "0.0"),
        ("Cancellation Rate", 'DIVIDE ( CALCULATE ( COUNTROWS ( reservation_facts ), reservation_facts[status] = "cancelled" ), COUNTROWS ( reservation_facts ) )', "0.0%"),
        ("Late Return Rate", f"DIVIDE ( CALCULATE ( COUNTROWS ( reservation_facts ), {done}, NOT ISBLANK ( reservation_facts[hours_late] ) ), [Completed Rentals] )", "0.0%"),
        ("Upgrade Rate", f"DIVIDE ( CALCULATE ( COUNTROWS ( reservation_facts ), {done}, reservation_facts[was_upgraded] = TRUE () ), [Completed Rentals] )", "0.0%"),
        ("Damage Rate", f"DIVIDE ( CALCULATE ( COUNTROWS ( reservation_facts ), {done}, reservation_facts[had_damage] = TRUE () ), [Completed Rentals] )", "0.0%"),
    ],
    REV: [("Charged Revenue", "SUM ( monthly_revenue[revenue] )", "R #,0")],
    UT: [("Utilisation", "DIVIDE ( SUM ( monthly_utilisation[rented_days] ), SUM ( monthly_utilisation[fleet_days] ) )", "0.0%")],
    LD: [("Revenue Turned Away", 'CALCULATE ( SUM ( lost_demand[estimated_revenue] ), lost_demand[reason_code] = "RN001" )', "R #,0"),
         ("Refused Requests", 'CALCULATE ( SUM ( lost_demand[requests] ), lost_demand[reason_code] = "RN001" )', "#,0")],
    FL: [("One-way Rentals", "CALCULATE ( SUM ( branch_flows[rentals] ), FILTER ( branch_flows, branch_flows[from_branch] <> branch_flows[to_branch] ) )", "#,0")],
    FS: [("Cars", "COUNTROWS ( fleet_status )", "#,0"),
         ("Cars Due Service Soon", "CALCULATE ( COUNTROWS ( fleet_status ), fleet_status[km_to_next_service] < 1500 )", "#,0")],
    CV: [("Customers", "COUNTROWS ( customer_value )", "#,0"),
         ("Customer Revenue", "SUM ( customer_value[revenue] )", "R #,0"),
         ("Revenue per Customer", "DIVIDE ( [Customer Revenue], [Customers] )", "R #,0")],
}
RELATIONSHIPS = []


def q(name: str) -> str:
    return f"'{name}'" if any(c in name for c in " %()-") else name


def table_tmdl(table: str, cols: list[tuple[str, str]]) -> str:
    t = "\t"
    out = [f"table {table}", f"{t}lineageTag: {gid(table)}", ""]
    for mname, expr, fmt in MEASURES.get(table, []):
        out.append(f"{t}measure {q(mname)} = {expr}")
        if fmt:
            out.append(f"{t*2}formatString: {fmt}")
        out.append(f"{t*2}lineageTag: {gid(table, 'm', mname)}")
        out.append("")
    for col, dtype in cols:
        out.append(f"{t}column {col}")
        out.append(f"{t*2}dataType: {dtype}")
        if col in FORMATS:
            out.append(f"{t*2}formatString: {FORMATS[col]}")
        out.append(f"{t*2}lineageTag: {gid(table, col)}")
        out.append(f"{t*2}summarizeBy: none")
        out.append(f"{t*2}sourceColumn: {col}")
        if (table, col) in SORT_BY:
            out.append(f"{t*2}sortByColumn: {SORT_BY[(table, col)]}")
        out.append("")
        out.append(f"{t*2}annotation SummarizationSetBy = User")
        out.append("")
    names = ", ".join(f'"{c}"' for c, _ in cols)
    types = ", ".join(f'{{"{c}", {M_TYPES[d]}}}' for c, d in cols)
    m = [
        "let",
        f'    Source = Csv.Document(Web.Contents("{RAW}{PATHS[table]}"), [Delimiter = ",", Encoding = 65001, QuoteStyle = QuoteStyle.Csv]),',
        "    Promoted = Table.PromoteHeaders(Source, [PromoteAllScalars = true]),",
        f"    Selected = Table.SelectColumns(Promoted, {{{names}}}, MissingField.UseNull),",
        "    Blanks = Table.ReplaceValue(Selected, \"\", null, Replacer.ReplaceValue, Table.ColumnNames(Selected)),",
        f'    Typed = Table.TransformColumnTypes(Blanks, {{{types}}}, "en-US")',
        "in",
        "    Typed",
    ]
    out.append(f"{t}partition {table} = m")
    out.append(f"{t*2}mode: import")
    out.append(f"{t*2}source =")
    out.extend(f"{t*4}{line}" for line in m)
    out.append("")
    return "\n".join(out)


def build_model() -> None:
    write(MODEL / "definition.pbism", {
        "$schema": f"{S}/item/semanticModel/definitionProperties/1.0.0/schema.json",
        "version": "4.0", "settings": {}})
    write(MODEL / ".platform", {
        "$schema": f"{S}/gitIntegration/platformProperties/2.0.0/schema.json",
        "metadata": {"type": "SemanticModel", "displayName": NAME},
        "config": {"version": "2.0", "logicalId": gid("model")}})
    d = MODEL / "definition"
    write(d / "database.tmdl", "database\n\tcompatibilityLevel: 1567\n")
    refs = "\n".join(f"ref table {t}" for t in TABLES)
    write(d / "model.tmdl",
          "model Model\n\tculture: en-US\n\tdefaultPowerBIDataSourceVersion: powerBI_V3\n"
          "\tsourceQueryCulture: en-US\n\tdataAccessOptions\n\t\tlegacyRedirects\n\t\treturnErrorValuesAsNull\n\n"
          "annotation PBI_QueryOrder = " + json.dumps(list(TABLES)) + "\n\n"
          f"{refs}\n")
    for table, cols in TABLES.items():
        write(d / "tables" / f"{table}.tmdl", table_tmdl(table, cols))
    rels = [f"relationship {gid('rel', f, fc)}\n\tfromColumn: {f}.{fc}\n\ttoColumn: {t}.{tc}\n"
            for f, fc, t, tc in RELATIONSHIPS]
    write(d / "relationships.tmdl", "\n".join(rels))


# ---------------------------------------------------------------------------
# Report (PBIR)
# ---------------------------------------------------------------------------
def lit(v) -> dict:
    if isinstance(v, bool):
        s = "true" if v else "false"
    elif isinstance(v, (int, float)):
        s = f"{v}D"
    else:
        s = "'" + str(v).replace("'", "''") + "'"
    return {"expr": {"Literal": {"Value": s}}}


def col(table: str, column: str) -> dict:
    return {"field": {"Column": {"Expression": {"SourceRef": {"Entity": table}}, "Property": column}},
            "queryRef": f"{table}.{column}", "nativeQueryRef": column}


def measure(table: str, name: str) -> dict:
    return {"field": {"Measure": {"Expression": {"SourceRef": {"Entity": table}}, "Property": name}},
            "queryRef": f"{table}.{name}", "nativeQueryRef": name}


def title(text: str) -> dict:
    return {"title": [{"properties": {"show": lit(True), "text": lit(text)}}]}


def visual(name, vtype, x, y, w, h, roles: dict, heading=None, objects=None, z=0):
    v = {"visualType": vtype,
         "query": {"queryState": {role: {"projections": projs} for role, projs in roles.items()}},
         "drillFilterOtherVisuals": True}
    if objects:
        v["objects"] = objects
    if heading:
        v["visualContainerObjects"] = title(heading)
    return name, {
        "$schema": f"{S}/item/report/definition/visualContainer/1.0.0/schema.json",
        "name": name,
        "position": {"x": x, "y": y, "z": z, "width": w, "height": h, "tabOrder": z},
        "visual": v,
    }


def slicer(name, x, y, w, h, table, column, heading):
    return visual(name, "slicer", x, y, w, h, {"Values": [col(table, column)]}, heading,
                  objects={"data": [{"properties": {"mode": lit("Dropdown")}}]})


def card(name, x, y, w, h, table, m, heading):
    return visual(name, "card", x, y, w, h, {"Values": [measure(table, m)]}, heading)


def colour_rule(table, colour_measure, prop="fill", obj="dataPoint", metadata=None):
    sel = {"data": [{"dataViewWildcard": {"matchingOption": 1}}]}
    if metadata:
        sel["metadata"] = metadata
    return {obj: [{"properties": {prop: {"solid": {"color": {"expr": {"Measure": {
        "Expression": {"SourceRef": {"Entity": table}}, "Property": colour_measure}}}}}}, "selector": sel}]}


PAGES = {
    "overview": ("Overview", [
        slicer("slicerBranch", 20, 16, 240, 64, RF, "pickup_branch", "Pickup branch"),
        card("cardRev", 276, 16, 240, 64, RF, "Revenue", "Revenue"),
        card("cardRentals", 532, 16, 240, 64, RF, "Completed Rentals", "Completed rentals"),
        card("cardPerRental", 788, 16, 230, 64, RF, "Revenue per Rental", "Revenue per rental"),
        card("cardDays", 1034, 16, 226, 64, RF, "Avg Rental Days", "Average rental days"),
        visual("colRevenue", "clusteredColumnChart", 20, 96, 1240, 320,
               {"Category": [col(REV, "month")], "Y": [measure(REV, "Charged Revenue")]}, "Revenue by month"),
        visual("barBranch", "clusteredBarChart", 20, 432, 610, 268,
               {"Category": [col(REV, "branch")], "Y": [measure(REV, "Charged Revenue")]}, "Revenue by branch"),
        visual("barType", "clusteredBarChart", 650, 432, 610, 268,
               {"Category": [col(REV, "charge_type")], "Y": [measure(REV, "Charged Revenue")]}, "Revenue by charge type"),
    ]),
    "fleet": ("Fleet", [
        slicer("slicerCategory", 20, 16, 240, 64, UT, "category_code", "Category"),
        card("cardUtil", 276, 16, 300, 64, UT, "Utilisation", "Fleet utilisation"),
        card("cardCars", 592, 16, 300, 64, FS, "Cars", "Cars in the fleet"),
        card("cardService", 908, 16, 352, 64, FS, "Cars Due Service Soon", "Cars within 1,500 km of a service"),
        visual("lineUtil", "lineChart", 20, 96, 1240, 300,
               {"Category": [col(UT, "month")], "Y": [measure(UT, "Utilisation")], "Series": [col(UT, "category_code")]},
               "Utilisation by category and month"),
        visual("tableFleet", "tableEx", 20, 412, 1240, 288, {"Values": [
            col(FS, "registration"), col(FS, "make"), col(FS, "model"), col(FS, "category_code"), col(FS, "current_branch"),
            col(FS, "status"), col(FS, "odometer_km"), col(FS, "km_to_next_service"), col(FS, "rentals"), col(FS, "maintenance_cost")]},
            "Fleet status"),
    ]),
    "demand": ("Lost demand", [
        card("cardLost", 20, 16, 400, 64, LD, "Revenue Turned Away", "Revenue turned away (no car available)"),
        card("cardRefused", 436, 16, 400, 64, LD, "Refused Requests", "Requests refused"),
        card("cardOneWay", 852, 16, 408, 64, FL, "One-way Rentals", "One-way rentals"),
        visual("barLostBranch", "clusteredBarChart", 20, 96, 610, 300,
               {"Category": [col(LD, "branch")], "Y": [measure(LD, "Revenue Turned Away")]}, "Revenue turned away by branch"),
        visual("barLostCat", "clusteredBarChart", 650, 96, 610, 300,
               {"Category": [col(LD, "category_code")], "Y": [measure(LD, "Revenue Turned Away")]}, "Revenue turned away by category"),
        visual("lineLost", "lineChart", 20, 412, 610, 288,
               {"Category": [col(LD, "month")], "Y": [measure(LD, "Revenue Turned Away")]}, "Revenue turned away by month"),
        visual("tableFlows", "tableEx", 650, 412, 610, 288, {"Values": [
            col(FL, "from_branch"), col(FL, "to_branch"), col(FL, "rentals")]}, "Rentals between branches"),
    ]),
    "service": ("Service quality", [
        card("cardCancel", 20, 16, 300, 64, RF, "Cancellation Rate", "Cancellation rate"),
        card("cardLate", 336, 16, 300, 64, RF, "Late Return Rate", "Late return rate"),
        card("cardUpgrade", 652, 16, 300, 64, RF, "Upgrade Rate", "Free upgrade rate"),
        card("cardDamage", 968, 16, 292, 64, RF, "Damage Rate", "Damage rate"),
        visual("barSegment", "clusteredBarChart", 20, 96, 610, 604,
               {"Category": [col(CV, "segment")], "Y": [measure(CV, "Customer Revenue")]}, "Revenue by customer segment"),
        visual("barTier", "clusteredColumnChart", 650, 96, 610, 604,
               {"Category": [col(CV, "loyalty_tier")], "Y": [measure(CV, "Revenue per Customer")]}, "Revenue per customer by loyalty tier"),
    ]),
}


def build_report() -> None:
    write(REPORT / "definition.pbir", {
        "$schema": f"{S}/item/report/definitionProperties/2.0.0/schema.json",
        "version": "4.0", "datasetReference": {"byPath": {"path": f"../{NAME}.SemanticModel"}}})
    write(REPORT / ".platform", {
        "$schema": f"{S}/gitIntegration/platformProperties/2.0.0/schema.json",
        "metadata": {"type": "Report", "displayName": NAME},
        "config": {"version": "2.0", "logicalId": gid("report")}})
    d = REPORT / "definition"
    write(d / "version.json", {"$schema": f"{S}/item/report/definition/versionMetadata/1.0.0/schema.json",
                               "version": "2.0.0"})
    theme = json.loads((ROOT / "theme.json").read_text())
    write(REPORT / "StaticResources" / "RegisteredResources" / "CarRentalDatabase.json", theme)
    write(REPORT / "StaticResources" / "SharedResources" / "BaseThemes" / "CY24SU10.json",
          {"name": "CY24SU10", "dataColors": theme["dataColors"], "foreground": "#252423",
           "background": "#FFFFFF", "tableAccent": theme["tableAccent"]})
    write(d / "report.json", {
        "$schema": f"{S}/item/report/definition/report/1.0.0/schema.json",
        "themeCollection": {
            "baseTheme": {"name": "CY24SU10", "reportVersionAtImport": "5.61", "type": "SharedResources"},
            "customTheme": {"name": "CarRentalDatabase.json", "reportVersionAtImport": "5.61",
                            "type": "RegisteredResources"}},
        "layoutOptimization": "None",
        "resourcePackages": [
            {"name": "SharedResources", "type": "SharedResources",
             "items": [{"name": "CY24SU10", "path": "BaseThemes/CY24SU10.json", "type": "BaseTheme"}]},
            {"name": "RegisteredResources", "type": "RegisteredResources",
             "items": [{"name": "CarRentalDatabase.json", "path": "CarRentalDatabase.json", "type": "CustomTheme"}]}],
        "settings": {"useStylableVisualContainerHeader": True, "exportDataMode": "AllowSummarized",
                     "defaultDrillFilterOtherVisuals": True, "allowChangeFilterTypes": True,
                     "useEnhancedTooltips": True, "useDefaultAggregateDisplayName": True},
    })
    write(d / "pages" / "pages.json", {"$schema": f"{S}/item/report/definition/pagesMetadata/1.0.0/schema.json",
                                       "pageOrder": list(PAGES), "activePageName": "overview"})
    for page, (display, visuals) in PAGES.items():
        write(d / "pages" / page / "page.json", {
            "$schema": f"{S}/item/report/definition/page/1.0.0/schema.json",
            "name": page, "displayName": display, "displayOption": "FitToPage", "height": 720, "width": 1280})
        for i, (vname, body) in enumerate(visuals):
            body["position"]["z"] = i * 1000
            body["position"]["tabOrder"] = i * 1000
            write(d / "pages" / page / "visuals" / vname / "visual.json", body)


def main() -> None:
    for folder in (REPORT, MODEL):
        if folder.exists():
            shutil.rmtree(folder)
    build_model()
    build_report()
    write(ROOT / f"{NAME}.pbip", {
        "$schema": f"{S}/pbip/pbipProperties/1.0.0/schema.json",
        "version": "1.0",
        "artifacts": [{"report": {"path": f"{NAME}.Report"}}],
        "settings": {"enableAutoRecovery": True}})
    write(ROOT / ".gitignore", "**/.pbi/localSettings.json\n**/.pbi/cache.abf\n")
    print("Power BI project written to", ROOT / f"{NAME}.pbip")


if __name__ == "__main__":
    main()
