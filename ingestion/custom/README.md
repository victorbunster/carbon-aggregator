# Custom coefficients

`coefficients.json` holds values a maintainer enters by hand, for materials with no better source. They are imported under the registry's own data source, `carbon-aggregator` (source type `CUSTOM`, the lowest priority in the selection rules):

```
python -m ingestion run custom --file ingestion/custom/coefficients.json
```

The file starts empty. Every entry needs review before it is published (`approve --reviewed`).

## Fields

Each entry in `coefficients` names its document and coefficient explicitly. Nothing is inferred.

| Field | Required | Meaning |
|---|---|---|
| `external_id`, `version`, `title`, `url` | yes | The document the value is based on. The url must be http(s). |
| `source_record_id` | yes | Stable id of this value within the document (for example `table 3, row "steel"`) |
| `gwp_indicator` | yes | `GWP-total`, `GWP-fossil`, `GWP-GHG` or another registry indicator, as published |
| `material_id` | yes | An existing registry material |
| `geography_code` | yes | For example `AU` or `AU-NSW` |
| `characterisation_method` | yes | How the value was characterised |
| `data_specificity` | yes | `product`, `manufacturer-average`, `industry-average` or `generic` |
| `declared_value`, `declared_unit` | yes | As published; the unit is `kg`, `t`, `m3` or `m2` |
| `declared_quantity`, `declared_value_unit` | no | Default `1` and `kgCO2e` (or `tCO2e`) |
| `modules`, `system_boundary` | no | Default `["A1", "A2", "A3"]` and `cradle-to-gate` |
| `name`, `source_url`, `source_attributes` | no | Record name, a more specific link, extra fields |
| `publication_date`, `valid_from`, `valid_until`, `document_notes` | no | Document dates (ISO 8601) and notes |

Example:

```json
{
  "coefficients": [
    {
      "external_id": "CA-2027-001", "version": "1", "title": "Maintainer estimate for ...",
      "url": "https://example.org/basis-of-estimate", "source_record_id": "entry 1",
      "gwp_indicator": "GWP-GHG", "material_id": "asphalt", "geography_code": "AU",
      "characterisation_method": "...", "data_specificity": "generic",
      "declared_value": 0.06, "declared_unit": "kg"
    }
  ]
}
```
