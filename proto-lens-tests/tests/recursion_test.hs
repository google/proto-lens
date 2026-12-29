-- Copyright 2026 Google LLC. All Rights Reserved.
--
-- Use of this source code is governed by a BSD-style
-- license that can be found in the LICENSE file or at
-- https://developers.google.com/open-source/licenses/bsd

{-# LANGUAGE BangPatterns #-}
module Main (main) where

import Control.Monad (replicateM)
import qualified Data.ByteString as B
import Data.Int (Int32)
import Data.List (isInfixOf)
import Data.Word (Word64)
import Data.ProtoLens
    ( decodeMessage
    , decodeMessageWithRecursionLimit
    , defMessage
    , defaultRecursionLimit
    , parseMessageDelimited
    )
import Data.ProtoLens.Encoding.Bytes (runParser, runParserWithRecursionLimit)
import Lens.Family2 ((^.))
import Proto.Google.Protobuf.Descriptor (DescriptorProto)
import Proto.Recursion (Node)
import qualified Proto.Recursion_Fields as F
import Test.Tasty (testGroup)
import Test.Tasty.HUnit (Assertion, assertBool, assertFailure, testCase, (@?=))

import Data.ProtoLens.TestUtil

main :: IO ()
main = testMain
    [ testGroup "length-delimited recursion" testLengthDelimited
    , testGroup "tag-delimited recursion" testTagDelimited
    , testGroup "mixed recursion" testMixed
    , testGroup "siblings" testSiblings
    , testGroup "custom recursion limit" testCustomLimit
    ]

-- | Build a wire payload nesting a length-delimited message field @fieldNum@
-- @depth@ times around @leaf@.  Uses a strict loop so very large depths
-- (e.g. 100,000) build without overflowing the test's own stack or heap.
nestedLengthDelimited :: Word64 -> Int -> B.ByteString -> B.ByteString
nestedLengthDelimited fieldNum depth leaf =
    B.concat (go depth (B.length leaf) [leaf])
  where
    tagBytes = toStrictByteString (varInt (fieldNum * 8 + 2))
    go 0 !_ acc = acc
    go !n !innerLen acc =
        let hdr = tagBytes <> toStrictByteString (varInt (fromIntegral innerLen))
            !newLen = innerLen + B.length hdr
        in go (n - 1) newLen (hdr : acc)

-- | Build a wire payload nesting a tag-delimited (group / DELIMITED) field
-- @fieldNum@ @depth@ times around @leaf@.
nestedDelimited :: Word64 -> Int -> B.ByteString -> B.ByteString
nestedDelimited fieldNum depth leaf =
    B.concat (replicate depth startTag ++ [leaf] ++ replicate depth endTag)
  where
    startTag = toStrictByteString (tagged fieldNum GroupStart)
    endTag = toStrictByteString (tagged fieldNum GroupEnd)

data Step = LengthStep Word64 | DelimitedStep Word64

-- | Wrap @leaf@ inside a sequence of outer-to-inner nesting steps.
nestedSteps :: [Step] -> B.ByteString -> B.ByteString
nestedSteps steps leaf =
    let (prefixes, suffixes) = go (B.length leaf) [] [] (reverse steps)
    in B.concat (prefixes ++ [leaf] ++ reverse suffixes)
  where
    go !_ ps ss [] = (ps, ss)
    go !innerLen ps ss (LengthStep fieldNum : rest) =
        let hdr = toStrictByteString (varInt (fieldNum * 8 + 2))
                  <> toStrictByteString (varInt (fromIntegral innerLen))
            !newLen = innerLen + B.length hdr
        in go newLen (hdr : ps) ss rest
    go !innerLen ps ss (DelimitedStep fieldNum : rest) =
        let startTag = toStrictByteString (tagged fieldNum GroupStart)
            endTag = toStrictByteString (tagged fieldNum GroupEnd)
            !newLen = innerLen + B.length startTag + B.length endTag
        in go newLen (startTag : ps) (endTag : ss) rest

leafValue :: Int32 -> B.ByteString
leafValue x = toStrictByteString (tagged 5 (VarInt (fromIntegral x)))

-- | Measure the nesting depth along @child@ / @delimitedChild@ and return the
-- innermost @value@.
nodeDepthAndValue :: Node -> (Int, Int32)
nodeDepthAndValue = go 0
  where
    go :: Int -> Node -> (Int, Int32)
    go !d n = case n ^. F.maybe'child of
        Just c -> go (d + 1) c
        Nothing -> case n ^. F.maybe'delimitedChild of
            Just c -> go (d + 1) c
            Nothing -> (d, n ^. F.value)

assertLeftContaining :: Show a => String -> Either String a -> Assertion
assertLeftContaining needle res = case res of
    Left err ->
        assertBool
            ("Expected error containing " ++ show needle ++ ", got: " ++ show err)
            (needle `isInfixOf` err)
    Right x ->
        assertFailure ("Expected Left containing " ++ show needle ++ ", got Right: " ++ show x)

assertRightNode :: Int -> Int32 -> Either String Node -> Assertion
assertRightNode expectedDepth expectedVal res = case res of
    Left err -> assertFailure ("Expected Right, got Left: " ++ err)
    Right node -> nodeDepthAndValue node @?= (expectedDepth, expectedVal)

testLengthDelimited :: [TestTree]
testLengthDelimited =
    [ testCase "defaultRecursionLimit is 100" $
        defaultRecursionLimit @?= 100
    , testCase "depth 0 succeeds" $
        assertRightNode 0 42 (decodeMessage (leafValue 42))
    , testCase "depth 50 succeeds" $
        assertRightNode 50 7 (decodeMessage (nestedLengthDelimited 1 50 (leafValue 7)))
    , testCase "depth 100 (exact default limit) succeeds" $
        assertRightNode 100 99
            (decodeMessage (nestedLengthDelimited 1 defaultRecursionLimit (leafValue 99)))
    , testCase "depth 101 fails cleanly" $
        assertLeftContaining "recursion limit exceeded"
            (decodeMessage (nestedLengthDelimited 1 (defaultRecursionLimit + 1) B.empty)
                :: Either String Node)
    , testCase "depth 100000 Node fails without stack overflow or OOM" $
        assertLeftContaining "recursion limit exceeded"
            (decodeMessage (nestedLengthDelimited 1 100000 B.empty)
                :: Either String Node)
    , testCase "depth 100000 DescriptorProto.nested_type fails without stack overflow or OOM" $
        -- Field 3 of google.protobuf.DescriptorProto is repeated nested_type.
        assertLeftContaining "recursion limit exceeded"
            (decodeMessage (nestedLengthDelimited 3 100000 B.empty)
                :: Either String DescriptorProto)
    , testCase "truncated submessage within limit still reports unexpected end of input" $
        assertLeftContaining "unexpected end of input"
            (decodeMessage (B.pack [0x0a, 0x05, 0x00]) :: Either String Node)
    ]

testTagDelimited :: [TestTree]
testTagDelimited =
    [ testCase "depth 100 (exact default limit) succeeds" $
        assertRightNode 100 13
            (decodeMessage (nestedDelimited 2 defaultRecursionLimit (leafValue 13)))
    , testCase "depth 101 fails cleanly" $
        assertLeftContaining "recursion limit exceeded"
            (decodeMessage (nestedDelimited 2 (defaultRecursionLimit + 1) B.empty)
                :: Either String Node)
    , testCase "depth 100000 fails without stack overflow or OOM" $
        assertLeftContaining "recursion limit exceeded"
            (decodeMessage (nestedDelimited 2 100000 B.empty)
                :: Either String Node)
    ]

testMixed :: [TestTree]
testMixed =
    [ testCase "alternating length-delimited and delimited at depth 100 succeeds" $ do
        let steps = take defaultRecursionLimit (cycle [LengthStep 1, DelimitedStep 2])
        assertRightNode defaultRecursionLimit 55
            (decodeMessage (nestedSteps steps (leafValue 55)))
    , testCase "alternating length-delimited and delimited at depth 101 fails" $ do
        let steps = take (defaultRecursionLimit + 1) (cycle [LengthStep 1, DelimitedStep 2])
        assertLeftContaining "recursion limit exceeded"
            (decodeMessage (nestedSteps steps B.empty) :: Either String Node)
    , testCase "alternating length-delimited and delimited at depth 100000 fails cleanly" $ do
        let steps = take 100000 (cycle [LengthStep 1, DelimitedStep 2])
        assertLeftContaining "recursion limit exceeded"
            (decodeMessage (nestedSteps steps B.empty) :: Either String Node)
    , testCase "length-delimited + delimited + unknown groups at combined depth 100 succeeds" $ do
        -- 50 length-delimited + 1 delimited + 49 unknown groups (field 99) = 100.
        let steps = replicate 50 (LengthStep 1)
                 ++ [DelimitedStep 2]
                 ++ replicate 49 (DelimitedStep 99)
        case decodeMessage (nestedSteps steps B.empty) :: Either String Node of
            Left err -> assertFailure err
            Right node -> nodeDepthAndValue node @?= (51, 0)
    , testCase "length-delimited + delimited + unknown groups at combined depth 101 fails" $ do
        -- 50 length-delimited + 1 delimited + 50 unknown groups (field 99) = 101.
        let steps = replicate 50 (LengthStep 1)
                 ++ [DelimitedStep 2]
                 ++ replicate 50 (DelimitedStep 99)
        assertLeftContaining "recursion limit exceeded"
            (decodeMessage (nestedSteps steps B.empty) :: Either String Node)
    , testCase "100 length-delimited followed by delimited fails immediately" $ do
        let steps = replicate defaultRecursionLimit (LengthStep 1) ++ [DelimitedStep 2]
        assertLeftContaining "recursion limit exceeded"
            (decodeMessage (nestedSteps steps B.empty) :: Either String Node)
    ]

testSiblings :: [TestTree]
testSiblings =
    [ testCase "250 sequential length-delimited siblings succeed" $ do
        let oneChild = toStrictByteString (tagged 3 (Lengthy (tagged 5 (VarInt 1))))
            bytes = B.concat (replicate 250 oneChild)
        case decodeMessage bytes :: Either String Node of
            Left err -> assertFailure err
            Right node -> length (node ^. F.children) @?= 250
    , testCase "250 sequential tag-delimited siblings succeed" $ do
        let oneChild = toStrictByteString
                (tagged 4 GroupStart <> tagged 5 (VarInt 1) <> tagged 4 GroupEnd)
            bytes = B.concat (replicate 250 oneChild)
        case decodeMessage bytes :: Either String Node of
            Left err -> assertFailure err
            Right node -> length (node ^. F.delimitedChildren) @?= 250
    ]

testCustomLimit :: [TestTree]
testCustomLimit =
    [ testCase "tighter limit (10) accepts depth 10 and rejects depth 11 (length-delimited)" $ do
        assertRightNode 10 4
            (decodeMessageWithRecursionLimit 10 (nestedLengthDelimited 1 10 (leafValue 4)))
        assertLeftContaining "recursion limit exceeded"
            (decodeMessageWithRecursionLimit 10 (nestedLengthDelimited 1 11 B.empty)
                :: Either String Node)
    , testCase "tighter limit (10) accepts depth 10 and rejects depth 11 (delimited + unknown groups)" $ do
        let okSteps = replicate 5 (LengthStep 1) ++ [DelimitedStep 2] ++ replicate 4 (DelimitedStep 99)
            badSteps = replicate 5 (LengthStep 1) ++ [DelimitedStep 2] ++ replicate 5 (DelimitedStep 99)
        case decodeMessageWithRecursionLimit 10 (nestedSteps okSteps B.empty) :: Either String Node of
            Left err -> assertFailure err
            Right node -> nodeDepthAndValue node @?= (6, 0)
        assertLeftContaining "recursion limit exceeded"
            (decodeMessageWithRecursionLimit 10 (nestedSteps badSteps B.empty)
                :: Either String Node)
    , testCase "higher limit (150) accepts depth 150 and rejects depth 151 (length-delimited)" $ do
        assertRightNode 150 8
            (decodeMessageWithRecursionLimit 150 (nestedLengthDelimited 1 150 (leafValue 8)))
        assertLeftContaining "recursion limit exceeded"
            (decodeMessageWithRecursionLimit 150 (nestedLengthDelimited 1 151 B.empty)
                :: Either String Node)
    , testCase "higher limit (150) accepts depth 150 and rejects depth 151 (delimited)" $ do
        assertRightNode 150 9
            (decodeMessageWithRecursionLimit 150 (nestedDelimited 2 150 (leafValue 9)))
        assertLeftContaining "recursion limit exceeded"
            (decodeMessageWithRecursionLimit 150 (nestedDelimited 2 151 B.empty)
                :: Either String Node)
    , testCase "limit 0 accepts flat message and rejects depth 1" $ do
        assertRightNode 0 7 (decodeMessageWithRecursionLimit 0 (leafValue 7))
        assertLeftContaining "recursion limit exceeded"
            (decodeMessageWithRecursionLimit 0 (nestedLengthDelimited 1 1 B.empty)
                :: Either String Node)
        assertLeftContaining "recursion limit exceeded"
            (decodeMessageWithRecursionLimit 0 (nestedDelimited 2 1 B.empty)
                :: Either String Node)
    , testCase "negative limit treated as 0" $ do
        assertRightNode 0 7 (decodeMessageWithRecursionLimit (-5) (leafValue 7))
        assertLeftContaining "recursion limit exceeded"
            (decodeMessageWithRecursionLimit (-5) (nestedLengthDelimited 1 1 B.empty)
                :: Either String Node)
    , testCase "decodeMessageWithRecursionLimit works with arbitrary Message type" $ do
        let ok = decodeMessageWithRecursionLimit 0 B.empty :: Either String DescriptorProto
        ok @?= Right (defMessage :: DescriptorProto)
    , testCase "parseMessageDelimited honors default and custom recursion limits" $ do
        let delimitedWire bs =
                toStrictByteString (varInt (fromIntegral (B.length bs))) <> bs
            d10 = delimitedWire (nestedLengthDelimited 1 10 (leafValue 4))
            d11 = delimitedWire (nestedLengthDelimited 1 11 B.empty)
            d100 = delimitedWire (nestedLengthDelimited 1 defaultRecursionLimit (leafValue 5))
            d101 = delimitedWire (nestedLengthDelimited 1 (defaultRecursionLimit + 1) B.empty)
            d150 = delimitedWire (nestedLengthDelimited 1 150 (leafValue 6))
            d151 = delimitedWire (nestedLengthDelimited 1 151 B.empty)
        assertRightNode defaultRecursionLimit 5 (runParser parseMessageDelimited d100)
        assertLeftContaining "recursion limit exceeded"
            (runParser parseMessageDelimited d101 :: Either String Node)
        assertRightNode 10 4 (runParserWithRecursionLimit 10 parseMessageDelimited d10)
        assertLeftContaining "recursion limit exceeded"
            (runParserWithRecursionLimit 10 parseMessageDelimited d11 :: Either String Node)
        assertRightNode 150 6 (runParserWithRecursionLimit 150 parseMessageDelimited d150)
        assertLeftContaining "recursion limit exceeded"
            (runParserWithRecursionLimit 150 parseMessageDelimited d151 :: Either String Node)
        case runParserWithRecursionLimit 10 (replicateM 20 parseMessageDelimited) (B.concat (replicate 20 d10))
                :: Either String [Node] of
            Left err -> assertFailure err
            Right nodes -> map nodeDepthAndValue nodes @?= replicate 20 (10, 4)
    ]
