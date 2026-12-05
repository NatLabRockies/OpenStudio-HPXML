# HPXML Schematron

The Schematron files in this directory define the rules used to validate that an HPXML file has the inputs required (or disallowed) for an OpenStudio-HPXML simulation.

- `EPvalidator.sch`: The Schematron document to edit.
- `EPvalidator_faster.sch`: Auto-generated from `EPvalidator.sch` as needed. This is the file actually used for validation; it merges rules into fewer patterns for faster validation.

The test `test_faster_schematron_doc_is_up_to_date` fails if `EPvalidator_faster.sch` is out of date.
