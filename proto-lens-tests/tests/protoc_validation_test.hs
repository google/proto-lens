-- Copyright 2026 Google LLC. All Rights Reserved.
--
-- Use of this source code is governed by a BSD-style
-- license that can be found in the LICENSE file or at
-- https://developers.google.com/open-source/licenses/bsd

{-# LANGUAGE OverloadedLabels #-}
{-# LANGUAGE OverloadedStrings #-}
module Main (main) where

import Control.Concurrent (forkIO, newEmptyMVar, putMVar, takeMVar)
import Control.Monad (forM_, void)
import qualified Data.ByteString as B
import Data.Char (GeneralCategory(..), generalCategory, isControl)
import Data.ProtoLens (decodeMessage, defMessage, encodeMessage)
import Data.ProtoLens.Labels ()
import qualified Data.Text as T
import Data.Text (Text)
import Lens.Family2 ((&), (.~), (^.))
import System.Exit (ExitCode(..))
import System.IO (hClose, hSetBinaryMode)
import System.Process
    ( CreateProcess(..)
    , StdStream(..)
    , proc
    , waitForProcess
    , withCreateProcess
    )
import Test.Tasty (testGroup)
import Test.Tasty.HUnit (assertBool, assertFailure, testCase, (@?=))

import Data.ProtoLens.Compiler.ModuleName (isValidModuleName, protoModuleName)
import Data.ProtoLens.TestUtil (TestTree, testMain)
import Proto.Google.Protobuf.Compiler.Plugin
    ( CodeGeneratorRequest
    , CodeGeneratorResponse
    )
import Proto.Google.Protobuf.Descriptor
    ( DescriptorProto
    , FieldDescriptorProto
    , FieldDescriptorProto'Label(..)
    , FieldDescriptorProto'Type(..)
    , FileDescriptorProto
    )

main :: IO ()
main = testMain
    [ moduleNameUnitTests
    , pluginProtocolTests
    ]

-- | Pure unit tests for Data.ProtoLens.Compiler.ModuleName.
moduleNameUnitTests :: TestTree
moduleNameUnitTests = testGroup "ModuleName"
    [ testCase "isValidModuleName accepts valid Haskell module names" $
        forM_ validModNames $ \m ->
            assertBool ("expected valid: " ++ show m) (isValidModuleName m)

    , testCase "isValidModuleName rejects invalid Haskell module names" $
        forM_ invalidModNames $ \m ->
            assertBool ("expected invalid: " ++ show m) (not $ isValidModuleName m)

    , testCase "protoModuleName produces valid module names for valid paths" $
        forM_ validPaths $ \(path, expected) -> do
            let modName = protoModuleName path
            modName @?= expected
            assertBool ("expected valid: " ++ show modName)
                ('.' `elem` modName && isValidModuleName modName)

    , testCase "protoModuleName produces invalid or bare names for unsafe paths" $
        forM_ invalidPaths $ \path -> do
            let modName = protoModuleName path
            assertBool ("expected rejected: " ++ show path ++ " -> " ++ show modName)
                (not ('.' `elem` modName && isValidModuleName modName))
    ]
  where
    validModNames =
        [ "Proto"
        , "Proto.Foo"
        , "Proto.Foo.Bar"
        , "Proto.Foo_1'"
        , "Proto.V1.MyMsg"
        , "Proto.\x00C9"  -- 'É' (UppercaseLetter)
        , "Proto.\x01C5"  -- 'ǅ' (TitlecaseLetter)
        ]
    invalidModNames =
        [ ""
        , "."
        , ".Proto"
        , "Proto."
        , "Proto..Foo"
        , "proto.Foo"
        , "Proto.foo"
        , "Proto.1Foo"
        , "Proto.Foo-"
        , "Proto.Foo Bar"
        , "Proto.Foo;Bar"
        , "Proto.Foo\nBar"
        , "Proto.X }{# OPTIONSGHC"
        ]
    validPaths =
        [ ("foo.proto", "Proto.Foo")
        , ("a/b_c-d.proto", "Proto.A.BCD")
        , ("foo.bar.proto", "Proto.Foo.Bar")
        , ("v1/my_msg.proto", "Proto.V1.MyMsg")
        ]
    invalidPaths =
        [ "x -}{-# OPTIONS_GHC -F -pgmF evil #-}{-.proto"
        , "x -}\n{-# OPTIONS_GHC -F -pgmF evil #-}\n{-.proto"
        , "foo\nbar.proto"
        , "foo\rbar.proto"
        , "1foo.proto"
        , "a/2024/foo.proto"
        , "foo-.proto"
        , "foo--}.proto"
        , "foo--bar.proto"
        , "../foo.proto"
        , "a/../b.proto"
        , "/foo.proto"
        , "./foo.proto"
        , ""
        , ".proto"
        , "foo bar.proto"
        , "foo;bar.proto"
        ]

-- | Hermetic plugin protocol tests feeding CodeGeneratorRequests directly to
-- proto-lens-protoc on stdin and verifying the decoded CodeGeneratorResponse.
pluginProtocolTests :: TestTree
pluginProtocolTests = testGroup "proto-lens-protoc"
    [ testCase "rejects multiline header comment breakout" $
        assertRejectedWith "Invalid Haskell module name" $ singleFileRequest
            "x -}\n{-# OPTIONS_GHC -F -pgmF evil #-}\n{-.proto"

    , testCase "rejects single-line header comment breakout" $
        assertRejectedWith "Invalid Haskell module name" $ singleFileRequest
            "x -}{-# OPTIONS_GHC -F -pgmF evil #-}{-.proto"

    , testCase "rejects directory-component payload" $
        assertRejectedWith "Invalid Haskell module name" $ singleFileRequest
            "x -}{-# OPTIONS_GHC -F -pgmF evil #-}{-/foo.proto"

    , testCase "rejects Haddock block-comment breakout via --}" $
        assertRejectedWith "Invalid Haskell module name" $
            mkRequest [mkFileWithMessage "foo--}bar.proto"] ["foo--}bar.proto"]

    , testCase "rejects path traversal and absolute names" $
        forM_ ["../evil.proto", "/abs/foo.proto"] $ \badName ->
            assertRejectedWith "Invalid Haskell module name" (singleFileRequest badName)

    , testCase "rejects empty, bare-extension, and trailing-slash names" $
        forM_ ["", ".proto", "foo/.proto", "foo/"] $ \badName ->
            assertRejectedWith "Proto file name has no base name" (singleFileRequest badName)

    , testCase "rejects benign target importing malicious direct dependency" $ do
        let badDep = "dep_a\ninjected = 1 :: Int\n-- .proto"
            depFile = mkFile badDep
            fooFile = mkFile "foo.proto" & #dependency .~ [badDep]
        assertRejectedWith "Invalid Haskell module name" $
            mkRequest [depFile, fooFile] ["foo.proto"]

    , testCase "rejects benign target publicly importing malicious direct dependency" $ do
        let badDep = "dep_a\ninjected = 1 :: Int\n-- .proto"
            depFile = mkFile badDep
            fooFile = mkFile "foo.proto"
                        & #dependency .~ [badDep]
                        & #publicDependency .~ [0]
        assertRejectedWith "Invalid Haskell module name" $
            mkRequest [depFile, fooFile] ["foo.proto"]

    , testCase "returns clean error when file_to_generate descriptor is missing" $
        assertRejectedWith "Proto file not found in descriptors: \"missing.proto\"" $
            mkRequest [mkFile "foo.proto"] ["missing.proto"]

    , testCase "returns clean error when direct dependency descriptor is missing" $ do
        let fooFile = mkFile "foo.proto" & #dependency .~ ["missing.proto"]
        assertRejectedWith "Proto file not found in descriptors: \"missing.proto\"" $
            mkRequest [fooFile] ["foo.proto"]

    , testCase "ignores unused transitive/option descriptors with non-Haskell names" $ do
        let unused = mkFile "unused-bad!.proto"
            transitiveDep = mkFileWithMessage "bad-name!.proto"
            directDep = mkFile "bar.proto"
                          & #dependency .~ ["bad-name!.proto"]
                          & #publicDependency .~ [0]
            refField :: FieldDescriptorProto
            refField = defMessage
                & #name .~ "ref"
                & #number .~ 1
                & #label .~ FieldDescriptorProto'LABEL_OPTIONAL
                & #type' .~ FieldDescriptorProto'TYPE_MESSAGE
                & #typeName .~ ".TestMsg"
            refMsg :: DescriptorProto
            refMsg = defMessage
                & #name .~ "Holder"
                & #field .~ [refField]
            fooFile = mkFile "foo.proto"
                        & #dependency .~ ["bar.proto"]
                        & #messageType .~ [refMsg]
        resp <- runProtocPlugin $
            mkRequest [unused, transitiveDep, directDep, fooFile] ["foo.proto"]
        assertAccepted resp ["Proto/Foo.hs", "Proto/Foo_Fields.hs"]

    , testCase "sanitizes header when payload is in stripped non-.proto extension" $ do
        let trickyName =
                "foo. -}\n\r\x0b\x0c\x7f\x85\x2028\x2029{-# OPTIONS_GHC -F -pgmF evil #-}{-"
        resp <- runProtocPlugin $ singleFileRequest trickyName
        assertAccepted resp ["Proto/Foo.hs", "Proto/Foo_Fields.hs"]
        forM_ (resp ^. #file) $ \f -> do
            let content = f ^. #content
            case T.lines content of
                (line1 : line2 : _) -> do
                    assertBool ("unexpected header prefix: " ++ show line1) $
                        "-- This file was auto-generated from " `T.isPrefixOf` line1
                    assertBool ("unexpected header suffix: " ++ show line1) $
                        " program." `T.isSuffixOf` line1
                    assertBool ("unsafe char remained in header: " ++ show line1) $
                        T.all (not . isUnsafeHeaderChar) line1
                    assertBool ("expected LANGUAGE pragma on line 2, got: " ++ show line2) $
                        "{-# LANGUAGE " `T.isPrefixOf` line2
                _ -> assertFailure $ "generated file too short: " ++ show content

    , testCase "emits single-line -- header for benign .proto file" $ do
        let benign = mkFileWithMessage "foo/bar_baz-1.proto"
        resp <- runProtocPlugin $ mkRequest [benign] ["foo/bar_baz-1.proto"]
        assertAccepted resp ["Proto/Foo/BarBaz1.hs", "Proto/Foo/BarBaz1_Fields.hs"]
        forM_ (resp ^. #file) $ \f ->
            case T.lines (f ^. #content) of
                (line1 : line2 : _) -> do
                    assertBool ("unexpected header: " ++ show line1) $
                        "-- This file was auto-generated from foo/bar_baz-1.proto by the "
                            `T.isPrefixOf` line1
                    assertBool ("expected LANGUAGE pragma on line 2, got: " ++ show line2) $
                        "{-# LANGUAGE " `T.isPrefixOf` line2
                _ -> assertFailure "generated file too short"
    ]

isUnsafeHeaderChar :: Char -> Bool
isUnsafeHeaderChar c =
    isControl c
    || generalCategory c == LineSeparator
    || generalCategory c == ParagraphSeparator

mkFile :: Text -> FileDescriptorProto
mkFile name = defMessage
    & #name .~ name
    & #syntax .~ "proto3"

mkFileWithMessage :: Text -> FileDescriptorProto
mkFileWithMessage name = mkFile name & #messageType .~ [msg]
  where
    msg :: DescriptorProto
    msg = defMessage
        & #name .~ "TestMsg"
        & #field .~ [fld]
    fld :: FieldDescriptorProto
    fld = defMessage
        & #name .~ "x"
        & #number .~ 1
        & #label .~ FieldDescriptorProto'LABEL_OPTIONAL
        & #type' .~ FieldDescriptorProto'TYPE_INT32

mkRequest :: [FileDescriptorProto] -> [Text] -> CodeGeneratorRequest
mkRequest files toGen = defMessage
    & #protoFile .~ files
    & #fileToGenerate .~ toGen

singleFileRequest :: Text -> CodeGeneratorRequest
singleFileRequest name = mkRequest [mkFile name] [name]

assertRejectedWith :: Text -> CodeGeneratorRequest -> IO ()
assertRejectedWith expectedSubstr req = do
    resp <- runProtocPlugin req
    case resp ^. #maybe'error of
        Just err
            | expectedSubstr `T.isInfixOf` err -> return ()
            | otherwise -> assertFailure $
                "expected error containing " ++ show expectedSubstr
                ++ ", got: " ++ show err
        Nothing -> assertFailure $
            "expected CodeGeneratorResponse.error, got: " ++ show resp
    map (^. #name) (resp ^. #file) @?= []

assertAccepted :: CodeGeneratorResponse -> [Text] -> IO ()
assertAccepted resp expectedNames = do
    case resp ^. #maybe'error of
        Just err | not (T.null err) ->
            assertFailure $ "unexpected plugin error: " ++ T.unpack err
        _ -> return ()
    map (^. #name) (resp ^. #file) @?= expectedNames

runProtocPlugin :: CodeGeneratorRequest -> IO CodeGeneratorResponse
runProtocPlugin req =
    let cp = (proc "proto-lens-protoc" [])
                { std_in = CreatePipe
                , std_out = CreatePipe
                , std_err = CreatePipe
                }
    in withCreateProcess cp $ \mIn mOut mErr ph -> case (mIn, mOut, mErr) of
        (Just hIn, Just hOut, Just hErr) -> do
            hSetBinaryMode hIn True
            hSetBinaryMode hOut True
            errVar <- newEmptyMVar
            void $ forkIO $ do
                errBytes <- B.hGetContents hErr
                putMVar errVar errBytes
            B.hPut hIn (encodeMessage req)
            hClose hIn
            outBytes <- B.hGetContents hOut
            errBytes <- takeMVar errVar
            exitCode <- waitForProcess ph
            case exitCode of
                ExitSuccess -> case decodeMessage outBytes of
                    Left e -> assertFailure $ "Failed to decode CodeGeneratorResponse: " ++ e
                    Right resp -> return resp
                ExitFailure n -> assertFailure $
                    "proto-lens-protoc exited with " ++ show n
                    ++ "; stderr: " ++ show errBytes
        _ -> assertFailure "withCreateProcess did not return expected pipe handles"
