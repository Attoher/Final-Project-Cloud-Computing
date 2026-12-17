import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(__file__))
from cli_adapter import ContractNotReady, RahmanCliAdapter


class AdapterContractTest(unittest.TestCase):
    def setUp(self):
        self.adapter = RahmanCliAdapter()

    def test_deploy_is_explicitly_unavailable(self):
        with self.assertRaises(ContractNotReady):
            self.adapter.deploy("demo", "registry/image:sha", "staging")

    def test_rollback_is_explicitly_unavailable(self):
        with self.assertRaises(ContractNotReady):
            self.adapter.rollback("demo", "registry/image:previous")


if __name__ == "__main__":
    unittest.main()
