Security
--------

- Updated the psych gem from 5.2.6 to 5.5.5 for three published advisories
  (GHSA-cc8r-2g8f-7gh9, GHSA-g66p-mmhj-j648 and GHSA-jq8v-72r3-49jr). Two are
  about crafted YAML that uses up memory or processor time. Onetime Secret
  parses YAML from its own configuration files. (!5244)
