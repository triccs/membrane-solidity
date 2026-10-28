import copy,unittest
import verify_mapping as m
class Controls(unittest.TestCase):
 @classmethod
 def setUpClass(cls):cls.data,cls.build,cls.source,cls.ast=m.read_inputs()
 def test_actual(self):self.assertEqual(m.analyze(self.data,self.build,self.source,self.ast)['status'],'STRUCTURAL_MAPPING_ONLY_GATE_OPEN')
 def reject_raw(self,change):
  raw=self.data[m.COVERAGE+'/lcov.info'];changed=change(raw)
  self.assertNotEqual(changed,raw)
  with self.assertRaises(ValueError):m.parse_lcov(changed)
 def test_nondominated_sequential_lines_not_contradiction(self):
  observations=m.analyze(self.data,self.build,self.source,self.ast)['counter_observations'];row=next(x for x in observations if x['label']=='first_checkpoint_dispatch')
  self.assertEqual(row['adjudication'],'ATTRIBUTION_QUESTION_ONLY_NO_COUNTER_CONTRADICTION')
  self.assertIn('len>0',row['reason'])
  self.assertTrue(row['inference'].startswith('No execution-frequency'))
 def test_duplicate_DA(self):self.reject_raw(lambda b:b.replace(b'DA:172,9',b'DA:172,9\nDA:172,9',1))
 def test_duplicate_branch(self):self.reject_raw(lambda b:b.replace(b'BRDA:173,0,0,-',b'BRDA:173,0,0,-\nBRDA:173,0,0,-',1))
 def test_duplicate_FNDA(self):self.reject_raw(lambda b:b.replace(b'FNDA:9,CuratorCarryLedger.onlyVault',b'FNDA:9,CuratorCarryLedger.onlyVault\nFNDA:9,CuratorCarryLedger.onlyVault',1))
 def test_totals(self):self.reject_raw(lambda b:b.replace(b'LF:439',b'LF:438',1))
 def test_source_changed(self):
  with self.assertRaises(ValueError):m.analyze(self.data,self.build,self.source+b' ',self.ast)
 def test_AST_changed(self):
  ast=copy.deepcopy(self.ast);ast['id']+=1
  with self.assertRaises(ValueError):m.analyze(self.data,self.build,self.source,ast)
if __name__=='__main__':unittest.main()
