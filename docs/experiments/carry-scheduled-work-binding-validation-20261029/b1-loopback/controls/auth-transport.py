"""Prospective transport-only controls; pure, no subprocess/server jobs."""
import hashlib,importlib.util,json,sys,tempfile,unittest
from unittest import mock
from pathlib import Path
sys.dont_write_bytecode=True
s=importlib.util.spec_from_file_location('b1_loopback_prospective','/private/tmp/keeper-binding-b1-loopback.py')
R=importlib.util.module_from_spec(s);s.loader.exec_module(R)
class TransportControls(unittest.TestCase):
    def test_prospective_still_blocked_before_tools(self):
        with self.assertRaisesRegex(ValueError,'root review and durable class repin'):
            R.transport_ready({'launch_state':'PROSPECTIVE-BLOCKED-PENDING-DURABLE-CLASSES-AND-ROOT-REVIEW'})
    def test_java_command_exact_loopback_classpath(self):
        p={'pins':{'java':{'path':'/pinned/java'},'apalache_jar':{'path':'/cached/apalache.jar'}},'durable_helper_classes_dir':'/published/classes'}
        cmd=R.java_command(p,Path('/private/tmp/owned-run'),12345)
        self.assertEqual(cmd,['/pinned/java','-Xmx1024m','-XX:+UseG1GC','-Djava.io.tmpdir=/private/tmp/owned-run/java-tmp','-Duser.home=/private/tmp/owned-run/java-home','-cp','/published/classes:/cached/apalache.jar','KeeperBindingLoopbackServer','12345'])
        self.assertNotIn('-jar',cmd);self.assertNotIn('server',cmd)
    def test_foreign_helper_and_explicit_owned_listener(self):
        p={'pins':{'apalache_jar':{'path':'/cached/apalache.jar'}}}
        self.assertTrue(R.foreign_helper_java('/java -cp /classes:/cached/apalache.jar KeeperBindingLoopbackServer 12345',p))
        for command in ['/java -cp /classes:/other.jar KeeperBindingLoopbackServer 12345','/java -cp /classes:/cached/apalache.jar UnrelatedMain','/java -version']:
            with self.subTest(command=command):self.assertFalse(R.foreign_helper_java(command,p))
        self.assertTrue(R.owner_ok(R.listener_rows('p55\nn127.0.0.1:12345\n',12345),55,12345))
        self.assertFalse(R.owner_ok(R.listener_rows('p56\nn127.0.0.1:12345\n',12345),55,12345))
        for address in ['*','0.0.0.0','[::]','192.0.2.1','127.0.0.2']:
            with self.subTest(address=address),self.assertRaises(ValueError):R.listener_rows('p55\nn'+address+':12345\n',12345)
    def test_bad_plan_sha_rejects_before_readiness_or_import(self):
        with tempfile.TemporaryDirectory(dir='/private/tmp') as directory:
            plan=Path(directory)/'plan.json';plan.write_bytes(b'{malformed-untrusted-json')
            with mock.patch.object(R,'PLAN',plan),mock.patch.object(R,'transport_ready',side_effect=AssertionError('readiness reached')) as ready,mock.patch.object(R,'load',side_effect=AssertionError('checker import reached')) as imported:
                calls=[lambda:R.outer({},'0'*64),lambda:R.supervise({},Path(directory),1,'0'*64)]
                for call in calls:
                    with self.subTest(entry=call),self.assertRaisesRegex(ValueError,'^frozen plan SHA differs$'):call()
                for flag in ['--execute','--supervise']:
                    with self.subTest(entry=flag),mock.patch.object(sys,'argv',['b1',flag,'--plan-sha256','0'*64,'--run',directory,'--deadline','1']),self.assertRaisesRegex(ValueError,'^frozen plan SHA differs$'):R.main()
                ready.assert_not_called();imported.assert_not_called()
    def test_mismatching_supplied_plan_rejects_before_readiness_or_import(self):
        with tempfile.TemporaryDirectory(dir='/private/tmp') as directory:
            plan=Path(directory)/'plan.json';raw=b'{"launch_state":"ROOT-REVIEWED-READY","pins":{"classcheck":{"path":"/untrusted-checker"}},"marker":1}'
            plan.write_bytes(raw);expected=hashlib.sha256(raw).hexdigest();different=json.loads(raw);different['marker']=True
            with mock.patch.object(R,'PLAN',plan),mock.patch.object(R,'transport_ready',side_effect=AssertionError('readiness reached')) as ready,mock.patch.object(R,'load',side_effect=AssertionError('checker import reached')) as imported:
                for call in [lambda:R.outer(different,expected),lambda:R.supervise(different,Path(directory),1,expected)]:
                    with self.subTest(entry=call),self.assertRaisesRegex(ValueError,'^supplied plan differs from authenticated bytes$'):call()
                ready.assert_not_called();imported.assert_not_called()
                supplied=json.loads(raw);trusted=R.authenticated_plan(expected,supplied)
                self.assertEqual(trusted,supplied);self.assertIsNot(trusted,supplied)
                supplied['marker']=2;self.assertEqual(trusted['marker'],1)
if __name__=='__main__':unittest.main(verbosity=2)
